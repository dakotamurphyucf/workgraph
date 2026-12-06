open Core

type job =
  | Job : (unit -> 'a) * 'a Eio.Promise.u -> job
  | Stop

type loaded =
  { store : Store.t
  ; state : State.t
  ; indexer : Planning_indexer.t
  ; planning_changed : Eio.Condition.t
  ; history_changed : Eio.Condition.t
  ; history_generation : int ref
  ; planning_admission : Admission.t list
  }

let make_loaded ~indexer ~store ~state =
  { store
  ; state
  ; indexer
  ; planning_admission = State.admission state
  ; planning_changed = Eio.Condition.create ()
  ; history_changed = Eio.Condition.create ()
  ; history_generation = ref (Store.cache_generation store)
  }
;;

type history_lane =
  | Fast
  | Slow
  | Indexed

type history_reply =
  { workspace : string
  ; root : string
  ; generation : int
  ; lane : history_lane
  ; capture : (Session_store.Capture.t * int) option
  ; keep_pin : bool
  ; result : (Jsonaf.t, Problem.t) Result.t
  ; resolver : (Jsonaf.t, Problem.t) Result.t Eio.Promise.u
  }

type history_completion =
  | History_reply of history_reply
  | History_index_finished of string

type history_index_target =
  { workspace : string
  ; root : string
  ; generation : int
  ; session : Session_id.t option
  ; include_cold : bool
  ; mutable capture : Session_store.Capture.t
  ; index : History_index.t
  }

(* Only methods evaluated entirely from the published State.t belong here.
   Disk-backed reads and joins must go through their owning dispatcher. *)
let reads_published_state = function
  | "workspace.get"
  | "workspace.overview"
  | "actor.list"
  | "label.list"
  | "status.list"
  | "project.list"
  | "project.get"
  | "project.brief"
  | "milestone.list"
  | "milestone.get"
  | "ticket.list"
  | "ticket.ready"
  | "ticket.resolve"
  | "ticket.context"
  | "ticket.blockers"
  | "ticket.readiness"
  | "comment.list"
  | "comment.get"
  | "comment.history"
  | "handoff.get"
  | "handoff.history"
  | "activity.since"
  | "resource.list"
  | "resource.history"
  | "resource.get" -> true
  | _ -> false
;;

let changes_workspace_scope = function
  | "workspace.create"
  | "workspace.register"
  | "workspace.open"
  | "workspace.close"
  | "workspace.unregister"
  | "workspace.restore"
  | "daemon.restore_all"
  | "daemon.shutdown" -> true
  | _ -> false
;;

(* These commands are prepared entirely from planning state. Uploads, history,
   lifecycle operations and other methods delimit groups in dispatcher order. *)
let can_group_write = function
  | "comment.add"
  | "ticket.update"
  | "fact.put"
  | "resource.put_text"
  | "run.register"
  | "ticket.claim_next"
  | "ticket.start"
  | "ticket.progress"
  | "ticket.finish" -> true
  | _ -> false
;;

type message =
  | Retention_tick
  | Retention_finished of (unit -> unit)
  | Capture_search of
      Service_admission.queued
      * Jsonaf.t
      * (Planning_indexer.t * int * Jsonaf.t, Problem.t) Result.t Eio.Promise.u
  | Capture_prefixes of
      string
      * Planning_indexer.t
      * Resource.t list
      * (Search.Text.Capture.t, Problem.t) Result.t Eio.Promise.u
  | Request of
      Service_admission.queued * Jsonaf.t * (Jsonaf.t, Problem.t) Result.t Eio.Promise.u
  | Queued_ticket_read of (unit -> unit)
  | Queued_history_append of (unit -> unit)
  | Flush_buffered_history of unit Eio.Promise.u
  | Wake_buffered_history
  | Drain_buffered_history of unit Eio.Promise.u
  | Export_finished of string * (unit, Problem.t) Result.t

type active_buffered_flush =
  { workspace : string
  ; value : loaded
  ; plan : Session_store.Buffered_flush.t
  ; persisted :
      ( (Session_store.Buffered_flush.persisted, Problem.t) Result.t
        , exn * Stdlib.Printexc.raw_backtrace )
        Result.t
        Eio.Promise.t
  ; timer : unit Eio.Promise.u
  }

type history_query =
  { workspace : string
  ; root : string
  ; generation : int
  ; lane : history_lane
  ; capture : Session_store.Capture.t
  ; planning_capture : (Agent_run.t * int) option
  ; method_ : string
  ; params : Jsonaf.t
  ; resolver : (Jsonaf.t, Problem.t) Result.t Eio.Promise.u
  }

type history_work =
  | History_query of history_query
  | Stop_history

type export_work =
  | Export of Export_job.t * Snapshot.t list * Export_run.Control.t
  | Stop_exports

type archive_access =
  { workspace : string
  ; destination : string
  }

let serve_with
      ~history_durability
      ~env
      ~registry
      ~listen
      ~handle_signals
      ~on_ready
      ~promote_waiting_reads
      ~planning_group_limits
      ~search_workers
  =
  let fs = (Eio.Stdenv.fs env :> Eio.Fs.dir_ty Eio.Path.t) in
  let diagnostic text = Platform.write_diagnostic (Eio.Stdenv.stderr env) text in
  Disk.absolute registry;
  Eio.Switch.run (fun sw ->
    let search_pool =
      Eio.Executor_pool.create
        ~sw
        ~domain_count:search_workers
        (Eio.Stdenv.domain_mgr env)
    in
    let buffered_writer =
      Eio.Executor_pool.create ~sw ~domain_count:1 (Eio.Stdenv.domain_mgr env)
    in
    let index_pool =
      Eio.Executor_pool.create ~sw ~domain_count:1 (Eio.Stdenv.domain_mgr env)
    in
    let loaded_capture ~store ~state =
      let build ~previous target =
        Eio.Executor_pool.submit_exn index_pool ~weight:1. (fun () ->
          State.index_search_since ~previous target)
      in
      let coalesce () = Eio.Time.Mono.sleep (Eio.Stdenv.mono_clock env) 0.010 in
      make_loaded
        ~indexer:(Planning_indexer.create ~sw ~coalesce ~build state)
        ~store
        ~state
    in
    let search_slots = Search_admission.create ~capacity:search_workers in
    let jobs = Eio.Stream.create 16 in
    let worker_switch, worker_switch_resolver = Eio.Promise.create () in
    Eio.Fiber.fork ~sw (fun () ->
      Eio.Domain_manager.run (Eio.Stdenv.domain_mgr env) (fun () ->
        Eio.Switch.run (fun worker_sw ->
          Eio.Promise.resolve worker_switch_resolver worker_sw;
          let rec loop () =
            match Eio.Stream.take jobs with
            | Stop -> ()
            | Job (f, resolver) ->
              let result = f () in
              Eio.Promise.resolve resolver result;
              loop ()
          in
          loop ())));
    let worker_sw = Eio.Promise.await worker_switch in
    let start_worker_job f =
      let promise, resolver = Eio.Promise.create () in
      Eio.Stream.add jobs (Job (f, resolver));
      promise
    in
    let worker f = Eio.Promise.await (start_worker_job f) in
    let registry_path = Eio.Path.(fs / registry) in
    let registry_file = Eio.Path.(registry_path / "registry.json") in
    let registry_lock =
      worker (fun () ->
        Disk.protect (fun () ->
          (* Format detection must not create a lock in an unsupported registry. *)
          (match Eio.Path.kind ~follow:false registry_file with
           | `Not_found -> ()
           | _ ->
             let probe = Disk.read registry_file |> Json.parse |> Disk.unwrap in
             Current_format.validate Registry probe |> Disk.unwrap);
          Disk.ensure_directory registry_path;
          let lock =
            Eio.Path.open_out
              ~sw:worker_sw
              ~create:(`If_missing 0o600)
              Eio.Path.(registry_path / "daemon.lock")
          in
          if not (Platform.lock_exclusive lock)
          then Json.fail Conflict "registry already served";
          lock))
      |> Disk.unwrap
    in
    let registry_state = ref Registry.empty in
    let loaded = ref String.Map.empty in
    let failures = ref String.Map.empty in
    let registry_failed = ref false in
    let registry_bytes = ref None in
    let save_registry candidate =
      if !registry_failed
      then Json.fail Outcome_unknown "registry requires daemon restart";
      let bytes = Registry.encode candidate |> Disk.unwrap in
      let expected_bytes = !registry_bytes in
      match
        worker (fun () ->
          Disk.protect (fun () ->
            let actual =
              match Eio.Path.kind ~follow:false registry_file with
              | `Not_found -> None
              | _ -> Some (Disk.read registry_file)
            in
            if not (Option.equal String.equal actual expected_bytes)
            then Json.fail Conflict "registry changed externally";
            Disk.replace registry_file bytes))
      with
      | Ok () ->
        registry_state := candidate;
        registry_bytes := Some bytes
      | Error error ->
        registry_failed := true;
        Json.fail
          Outcome_unknown
          ("registry write outcome requires restart: " ^ error.message)
    in
    let open_root ~validate root =
      worker (fun () -> Store.open_existing_for_daemon ~validate ~sw:worker_sw ~fs ~root)
      |> Disk.unwrap
    in
    let check_known store (registration : Registry.Registration.t) =
      Option.iter registration.known_head ~f:(fun digest ->
        if not (Store.has_ancestor store ~digest)
        then Json.fail Conflict "workspace head diverged from last closed head");
      Option.iter registration.known_history_head ~f:(fun digest ->
        ignore
          (Store.with_history store ~f:(fun journal ->
             Session_store.capture_at journal ~head:(Some digest))
           |> Disk.unwrap
           : Session_store.Capture.t))
    in
    let validate_registration ~id registration store state =
      if not (String.equal id (Id.Workspace.to_string (State.workspace state)))
      then Json.fail Conflict "registered workspace identity changed";
      check_known store registration
    in
    let saved_bytes =
      worker (fun () ->
        Disk.protect (fun () ->
          match Eio.Path.kind ~follow:false registry_file with
          | `Not_found -> None
          | _ -> Some (Disk.read registry_file)))
      |> Disk.unwrap
    in
    registry_bytes := saved_bytes;
    registry_state
    := Option.value_map saved_bytes ~default:Registry.empty ~f:(fun bytes ->
         Registry.decode bytes |> Disk.unwrap);
    Map.iteri !registry_state.registrations ~f:(fun ~key:id ~data:r ->
      if r.is_open
      then (
        let result =
          Json.decode (fun () ->
            let store, state = open_root ~validate:(validate_registration ~id r) r.root in
            loaded_capture ~store ~state)
        in
        match result with
        | Ok value -> loaded := Map.set !loaded ~key:id ~data:value
        | Error error -> failures := Map.set !failures ~key:id ~data:error));
    let requests = Eio.Stream.create 128 in
    let ingress = Service_admission.create () in
    let now () = Eio.Time.Mono.now (Eio.Stdenv.mono_clock env) in
    let history_lane_limit = 16 in
    let indexed_history_limit = 4 in
    let history_catchup_limit = 4 in
    let history_fast_jobs = Eio.Stream.create history_lane_limit in
    let history_slow_jobs =
      Eio.Stream.create (history_lane_limit + indexed_history_limit)
    in
    let history_fast_count = ref 0 in
    let history_slow_count = ref 0 in
    let indexed_history_count = ref 0 in
    let stop_history_catchups = Atomic.make false in
    let archive_draining = Atomic.make None in
    let history_reads_blocked workspace =
      Option.exists (Atomic.get archive_draining) ~f:(String.equal workspace)
    in
    let history_pins = ref String.Map.empty in
    let history_changed = Eio.Condition.create () in
    let archive_changed = Eio.Condition.create () in
    let next_archive_generation = ref 0 in
    let rotate_history_generation value =
      (* Generations assigned when opening a Store are nonnegative. Retiring
         extents also invalidates the caches on both independent read lanes. *)
      Int.decr next_archive_generation;
      value.history_generation := !next_archive_generation
    in
    let history_cache = History_capture_cache.create () in
    let history_completions =
      Eio.Stream.create
        ((2 * history_lane_limit) + indexed_history_limit + history_catchup_limit)
    in
    (* Completion owns only listener-domain admission, pins and read cache. A
       reader that released its root may reply while the persistence owner is
       publishing, independent of the order of subsequent writes. *)
    Eio.Fiber.fork_daemon ~sw (fun () ->
      let release_pin workspace =
        (match Map.find !history_pins workspace with
         | Some n when n > 1 ->
           history_pins := Map.set !history_pins ~key:workspace ~data:(n - 1)
         | Some _ | None -> history_pins := Map.remove !history_pins workspace);
        Eio.Condition.broadcast history_changed;
        Eio.Condition.broadcast archive_changed
      in
      let rec finish () =
        (match Eio.Stream.take history_completions with
         | History_index_finished workspace -> release_pin workspace
         | History_reply
             { workspace; root; generation; lane; capture; keep_pin; result; resolver } ->
           (match lane with
            | Fast -> decr history_fast_count
            | Slow -> decr history_slow_count
            | Indexed -> decr indexed_history_count);
           Option.iter capture ~f:(fun (capture, weight) ->
             History_capture_cache.add history_cache ~root ~generation ~capture ~weight);
           if not keep_pin then release_pin workspace;
           Eio.Promise.resolve resolver result);
        finish ()
      in
      finish ());
    let requested_head capture params =
      match Json.optional params "head" with
      | None -> Session_store.Capture.head capture
      | Some `Null -> None
      | Some value -> Some (Json.text value)
    in
    let start_history_worker queue =
      Eio.Fiber.fork ~sw (fun () ->
        Eio.Domain_manager.run (Eio.Stdenv.domain_mgr env) (fun () ->
          let indexes = ref [] in
          let captures = History_capture_cache.create () in
          let deferred = Queue.create () in
          let catchups : history_index_target Queue.t = Queue.create () in
          let remember_index ~root ~generation index =
            indexes
            := (root, generation, index)
               :: List.take
                    (List.filter !indexes ~f:(fun (cached_root, _, _) ->
                       not (String.equal root cached_root)))
                    7
          in
          let matches_root ~root ~generation (target : history_index_target) =
            String.equal root target.root && generation = target.generation
          in
          let schedule_catchup
                ({ workspace; root; generation; session; include_cold; capture; _ } as
                 target)
            =
            match
              Queue.find catchups ~f:(fun existing ->
                matches_root ~root ~generation existing
                && Bool.equal include_cold existing.include_cold
                && Option.equal Session_id.equal session existing.session)
            with
            | Some existing ->
              if
                Session_store.Capture.sequence existing.capture
                < Session_store.Capture.sequence capture
              then existing.capture <- capture;
              false
            | None ->
              if
                Atomic.get stop_history_catchups
                || history_reads_blocked workspace
                || Queue.length catchups >= history_catchup_limit
              then false
              else (
                Queue.enqueue catchups target;
                true)
          in
          let run_catchup_step () =
            Option.iter (Queue.dequeue catchups) ~f:(fun target ->
              let release () =
                Eio.Stream.add
                  history_completions
                  (History_index_finished target.workspace)
              in
              if
                Atomic.get stop_history_catchups || history_reads_blocked target.workspace
              then release ()
              else (
                remember_index
                  ~root:target.root
                  ~generation:target.generation
                  target.index;
                match
                  History_index.advance
                    target.index
                    target.capture
                    ?session:target.session
                    ~include_cold:target.include_cold
                    ~max_events:16
                    ()
                with
                | Ok Incomplete -> Queue.enqueue catchups target
                | Ok Complete | Error _ -> release ()))
          in
          let rec run_query
                    { workspace
                    ; root
                    ; generation
                    ; lane
                    ; capture
                    ; planning_capture
                    ; method_
                    ; params
                    ; resolver
                    }
            =
            let resolved = ref None in
            let catchup = ref None in
            let result =
              Disk.protect (fun () ->
                let head = requested_head capture params in
                if not (Session_store.Capture.contains_head capture head)
                then Json.fail Conflict "history capture head is not an ancestor";
                let capture =
                  if Option.equal String.equal (Session_store.Capture.head capture) head
                  then capture
                  else (
                    match
                      History_capture_cache.find
                        captures
                        ~root
                        ~generation
                        ~workspace:(Session_store.Capture.workspace capture)
                        ~head
                    with
                    | Some cached -> cached
                    | None ->
                      Session_store.resolve_capture capture ~fs ~root ~head |> Disk.unwrap)
                in
                let weight = History_capture_cache.weight capture in
                History_capture_cache.add captures ~root ~generation ~capture ~weight;
                resolved := Some (capture, weight);
                let index =
                  match
                    List.find !indexes ~f:(fun (cached_root, cached_generation, _) ->
                      String.equal root cached_root && generation = cached_generation)
                  with
                  | Some (_, _, index) -> index
                  | None ->
                    (match Queue.find catchups ~f:(matches_root ~root ~generation) with
                     | Some target -> target.index
                     | None -> History_index.create ~fs ~root)
                in
                remember_index ~root ~generation index;
                if String.equal method_ "history.search"
                then (
                  let session =
                    Option.map
                      (Json.optional params "session_id")
                      ~f:Session_id.t_of_jsonaf
                  in
                  let include_cold =
                    match Json.optional params "include_cold" with
                    | Some `True -> true
                    | None | Some _ -> false
                  in
                  match lane with
                  | Fast -> assert false
                  | Indexed ->
                    (match
                       History_index.advance
                         index
                         capture
                         ?session
                         ~include_cold
                         ~max_events:4
                         ()
                       |> Disk.unwrap
                     with
                     | Complete -> ()
                     | Incomplete ->
                       catchup
                       := Some
                            { workspace
                            ; root
                            ; generation
                            ; session
                            ; include_cold
                            ; capture
                            ; index
                            })
                  | Slow ->
                    let rec advance () =
                      let progress =
                        History_index.advance
                          index
                          capture
                          ?session
                          ~include_cold
                          ~max_events:16
                          ()
                        |> Disk.unwrap
                      in
                      (* A bounded lexical step is a scheduling point. The same
                           fiber owns both paths, and exact requests stay FIFO. *)
                      Eio.Fiber.yield ();
                      run_indexed_waiter ();
                      run_catchup_step ();
                      remember_index ~root ~generation index;
                      match progress with
                      | Complete -> ()
                      | Incomplete -> advance ()
                    in
                    advance ());
                match planning_capture with
                | None ->
                  History_command.query capture ~fs ~root ~index ~method_ ~params
                  |> Disk.unwrap
                | Some (runs, workspace_revision) ->
                  let view = Run_sessions.create capture in
                  if String.equal method_ "run.sessions"
                  then (
                    let selected =
                      Api_codec.decode Run_sessions_api.Request.codec params
                      |> Disk.unwrap
                    in
                    let run =
                      match
                        Agent_run.get_run runs (Run_sessions_api.Request.run selected)
                      with
                      | Some run -> run
                      | None -> Json.fail Not_found "run not found"
                    in
                    Run_sessions.read view ~run ~workspace_revision ~params |> Disk.unwrap)
                  else Run_sessions.query view ~runs ~method_ ~params |> Disk.unwrap)
            in
            let keep_pin =
              Result.is_ok result && Option.exists !catchup ~f:schedule_catchup
            in
            Eio.Stream.add
              history_completions
              (History_reply
                 { workspace
                 ; root
                 ; generation
                 ; lane
                 ; capture = !resolved
                 ; keep_pin
                 ; result
                 ; resolver
                 })
          and run_indexed_waiter () =
            match Eio.Stream.take_nonblocking queue with
            | None -> ()
            | Some (History_query ({ lane = Indexed; _ } as query)) -> run_query query
            | Some work ->
              Queue.enqueue deferred work;
              run_indexed_waiter ()
          in
          let rec loop () =
            let work =
              match Queue.dequeue deferred with
              | Some _ as work -> work
              | None when Queue.is_empty catchups -> Some (Eio.Stream.take queue)
              | None -> Eio.Stream.take_nonblocking queue
            in
            match work with
            | Some Stop_history -> ()
            | Some (History_query query) ->
              run_query query;
              run_catchup_step ();
              loop ()
            | None ->
              run_catchup_step ();
              Eio.Fiber.yield ();
              loop ()
          in
          loop ()))
    in
    start_history_worker history_fast_jobs;
    start_history_worker history_slow_jobs;
    let exports = Eio.Stream.create 8 in
    let active_exports = ref String.Map.empty in
    let exports_changed = Eio.Condition.create () in
    let recovered_exports =
      Map.map !registry_state.exports ~f:(fun job ->
        match job.Export_job.status with
        | Running | Interrupted -> worker (fun () -> Export_run.recover job ~fs)
        | Completed | Failed | Canceled -> job)
    in
    if
      not
        (String.equal
           (Json.canonical
              (Json.obj
                 (Map.to_alist !registry_state.exports
                  |> List.map ~f:(fun (id, job) -> id, Export_job.to_json job))))
           (Json.canonical
              (Json.obj
                 (Map.to_alist recovered_exports
                  |> List.map ~f:(fun (id, job) -> id, Export_job.to_json job)))))
    then save_registry { !registry_state with exports = recovered_exports };
    Eio.Fiber.fork ~sw (fun () ->
      Eio.Domain_manager.run (Eio.Stdenv.domain_mgr env) (fun () ->
        let rec loop () =
          match Eio.Stream.take exports with
          | Stop_exports -> ()
          | Export (job, snapshots, control) ->
            let result = Export_run.run job ~fs ~snapshots ~control in
            Eio.Stream.add requests (Export_finished (job.id, result));
            loop ()
        in
        loop ()));
    let find_export id =
      match Map.find !registry_state.exports id with
      | Some job -> job
      | None -> Json.fail Not_found "export job not found"
    in
    let active_archive : archive_access option ref = ref None in
    let require_no_archive id =
      if
        Option.exists !active_archive ~f:(fun archive ->
          String.equal archive.workspace id)
      then Json.fail Conflict "workspace pinned by an archive job"
    in
    let has_export_pin id =
      Map.existsi !active_exports ~f:(fun ~key:job_id ~data:_ ->
        Export_job.contains (find_export job_id) ~workspace:id)
    in
    let ensure_unpinned id =
      require_no_archive id;
      if Map.mem !history_pins id
      then Json.fail Conflict "workspace pinned by active history query";
      if has_export_pin id
      then Json.fail Conflict "workspace pinned by active export; wait or cancel the job"
    in
    let await_archive_readers workspace =
      while Map.mem !history_pins workspace || has_export_pin workspace do
        Eio.Condition.await_no_mutex archive_changed
      done
    in
    let canonical_root root =
      worker (fun () ->
        Disk.protect (fun () ->
          Disk.absolute root;
          let path = Eio.Path.(fs / root) in
          (match Eio.Path.kind ~follow:false path with
           | `Directory | `Not_found -> ()
           | _ -> Json.fail Invalid_argument "expected a real directory or fresh path");
          let rec resolve path =
            match Eio.Path.kind ~follow:true path with
            | `Directory -> Platform.realpath (Eio.Path.native_exn path)
            | `Not_found ->
              (match Eio.Path.split path with
               | Some (parent, name) ->
                 let parent = resolve parent in
                 if String.equal name "."
                 then parent
                 else if String.equal name ".."
                 then Filename.dirname parent
                 else Filename.concat parent name
               | None -> Json.fail Invalid_argument "directory path has no parent")
            | _ -> Json.fail Invalid_argument "path ancestor must be a directory"
          in
          resolve path))
      |> Disk.unwrap
    in
    let overlaps left right =
      let contains parent child =
        String.equal parent child
        || String.is_prefix
             child
             ~prefix:(if String.equal parent "/" then "/" else parent ^ "/")
      in
      contains left right || contains right left
    in
    (* Resolve existing parents so aliases cannot bypass admission. This is a
       trusted-local ownership guard, not a sandbox against concurrent renames. *)
    let ensure_disjoint ?archive_for ~key root =
      let check other =
        if overlaps root (canonical_root other)
        then Json.fail Conflict "directory overlaps registered or reserved storage"
      in
      let check_archive other =
        if
          overlaps root other
          && (Option.is_none archive_for || not (String.equal root other))
        then Json.fail Conflict "directory overlaps an archive destination"
      in
      check registry;
      Map.iter !registry_state.registrations ~f:(fun r -> check r.root);
      Map.iteri !registry_state.creates ~f:(fun ~key:other ~data:r ->
        if not (String.equal key other) then check r.root);
      Map.iteri !registry_state.restores ~f:(fun ~key:other ~data:plan ->
        if not (String.equal key other)
        then List.iter plan.targets ~f:(fun target -> check target.root));
      Map.iteri !active_exports ~f:(fun ~key:id ~data:_ ->
        check (find_export id).destination);
      Map.iteri !registry_state.retention ~f:(fun ~key:workspace ~data:control ->
        if not (Option.exists archive_for ~f:(String.equal workspace))
        then Option.iter control.policy.destination ~f:check_archive);
      Option.iter !active_archive ~f:(fun archive -> check_archive archive.destination)
    in
    let stopping = Atomic.make false in
    let get_loaded id =
      match Map.find !loaded id with
      | Some value -> value
      | None -> Json.fail Workspace_closed "workspace is closed or unavailable"
    in
    let enqueue_history value ~workspace ~current ~method_ ~params resolver =
      if history_reads_blocked workspace
      then
        Json.fail Conflict "history archive is draining reads; retry with bounded backoff";
      let root = Store.root value.store in
      let generation = !(value.history_generation) in
      let head = requested_head current params in
      if not (Session_store.Capture.contains_head current head)
      then Json.fail Conflict "history capture head is not an ancestor";
      let capture =
        match Session_store.Capture.recent_capture current head with
        | Some capture -> capture
        | None ->
          Option.value
            (History_capture_cache.find
               history_cache
               ~root
               ~generation
               ~workspace:(Session_store.Capture.workspace current)
               ~head)
            ~default:current
      in
      let queue, lane, count, limit =
        if
          String.equal method_ "history.search"
          && Option.is_none (Json.optional params "head")
          && Option.value_map
               (Json.optional params "freshness")
               ~default:false
               ~f:(function
               | `String "indexed" -> true
               | _ -> false)
        then history_slow_jobs, Indexed, indexed_history_count, indexed_history_limit
        else if
          String.equal method_ "history.search"
          || (Option.is_some head
              && not (Option.equal String.equal (Session_store.Capture.head capture) head)
             )
        then history_slow_jobs, Slow, history_slow_count, history_lane_limit
        else history_fast_jobs, Fast, history_fast_count, history_lane_limit
      in
      if !count >= limit
      then
        Json.fail
          Conflict
          "history read lane is full; retry with bounded backoff; writes use separate \
           admission";
      let params =
        match params with
        | `Object fields ->
          Json.obj
            (List.filter fields ~f:(fun (key, _) -> not (String.equal key "workspace_id")))
        | _ -> Json.fail Invalid_argument "params must be an object"
      in
      history_pins
      := Map.update !history_pins workspace ~f:(function
           | None -> 1
           | Some n -> n + 1);
      incr count;
      Eio.Stream.add
        queue
        (History_query
           { workspace
           ; root
           ; generation
           ; lane
           ; capture
           ; planning_capture =
               (if
                  List.mem
                    [ "run.get"; "run.list"; "run.sessions" ]
                    method_
                    ~equal:String.equal
                then Some (State.agent_runs value.state, State.revision value.state)
                else None)
           ; method_
           ; params
           ; resolver
           })
    in
    let fresh_id prefix =
      let bytes = Cstruct.create 32 in
      Eio.Flow.read_exact (Eio.Stdenv.secure_random env) bytes;
      prefix ^ Json.hash (Cstruct.to_string bytes)
    in
    let fresh_domain_id kind =
      fresh_id
        (match kind with
         | Id_resolution.Kind.Project -> "project_"
         | Milestone -> "milestone_"
         | Ticket -> "ticket_"
         | Comment -> "comment_"
         | Resource -> "resource_")
    in
    (* Reserve before enqueue can yield. After acceptance the dispatcher owns the
       reservation even if the requesting connection goes away. *)
    let pending_scope_changes = ref 0 in
    let publishing_write = ref false in
    let history_publication = ref None in
    (* The FIFO and this service-domain index refer to the same one-shot read.
       Only accepted queue entries are indexed. Admission and the stream bound
       still apply while a caller is waiting to enqueue. *)
    let waiting_ticket_reads = Doubly_linked.create () in
    (* One observer may reserve the next dispatcher turn independently of the
       bounded request stream. A saturated stream can have hundreds of fibers
       waiting even to insert their FIFO marker. *)
    let reserved_feed = ref None in
    let serving_request = ref false in
    let feed_slot_available = ref false in
    (* With queued work, coalesce wakeups into short batches. An idle daemon
       or a scope barrier drains the reservation before the dispatcher parks
       or changes workspace generation. No timer or polling fiber is needed. *)
    let last_feed_service = ref None in
    let feed_due () =
      Eio.Stream.is_empty requests
      || Option.value_map !last_feed_service ~default:true ~f:(fun last ->
        Float.(Mtime.Span.to_float_ns (Mtime.span last (now ())) >= 25_000_000.))
    in
    let consume_feed_slot () =
      feed_slot_available := false;
      last_feed_service := Some (now ())
    in
    let serve_reserved_feed () =
      match !reserved_feed with
      | None -> ()
      | Some read ->
        reserved_feed := None;
        consume_feed_slot ();
        read ()
    in
    (* Prefer a waiting ticket only when it is at least 100 ms old and the
       storage worker is still busy after 2 ms. At most one such read runs
       per commit. Lifecycle reservations are checked again after the wait. *)
    let await_publication publication =
      if !feed_slot_available && Int.equal !pending_scope_changes 0 && feed_due ()
      then serve_reserved_feed ();
      (match Doubly_linked.first waiting_ticket_reads with
       | Some (enqueued, read)
         when Int.equal !pending_scope_changes 0
              && Float.(
                   Mtime.Span.to_float_ns (Mtime.span enqueued (now ())) >= 100_000_000.)
         ->
         Eio.Fiber.first
           (fun () -> ignore (Eio.Promise.await publication))
           (fun () ->
              Eio.Time.Mono.sleep (Eio.Stdenv.mono_clock env) 0.002;
              if
                Int.equal !pending_scope_changes 0
                && not (Eio.Promise.is_resolved publication)
              then read ())
       | _ -> ());
      Eio.Promise.await publication
    in
    let validate_request request =
      Protocol.validate_server_request request |> Disk.unwrap;
      let method_ = Json.text (Json.field request "method") in
      let params = Option.value (Json.optional request "params") ~default:(Json.obj []) in
      if
        !registry_failed
        && not
             (List.mem
                [ "initialize"; "workspace.list"; "daemon.health"; "daemon.shutdown" ]
                method_
                ~equal:String.equal)
      then Json.fail Outcome_unknown "registry requires daemon restart";
      Option.iter (Api_catalog.validate_request ~method_ ~params) ~f:Disk.unwrap;
      method_, params
    in
    let search_inputs request =
      let _, params = validate_request request in
      let value = get_loaded (Json.text (Json.field params "workspace_id")) in
      let through =
        match Json.optional params "freshness" with
        | Some (`String "published") -> State.revision value.state
        | _ -> 0
      in
      value.indexer, through, params
    in
    let mutation_inputs ~method_ params =
      let identity, parameters = Mutation_request.of_params params |> Disk.unwrap in
      let key = Mutation_request.key identity in
      let request_hash = Mutation_request.request_hash identity ~method_ ~parameters in
      identity, parameters, key, request_hash
    in
    let resolve_ids ~method_ params =
      Id_resolution.resolve ~method_ ~params ~fresh:fresh_domain_id |> Disk.unwrap
    in
    let prepare state (identity : Mutation_request.t) command =
      let time = Eio.Time.now (Eio.Stdenv.clock env) in
      let timestamp =
        Time_ns.of_span_since_epoch (Time_ns.Span.of_sec time) |> Time_ns.to_string_utc
      in
      State.prepare_submission
        ~defer_search_index:true
        state
        ?run:identity.run
        ~now_unix_ms:(Int64.of_float (time *. 1000.))
        command
        ~actor:identity.actor
        ~timestamp
    in
    let publish_state id value state =
      Planning_indexer.publish value.indexer state;
      loaded
      := Map.set
           !loaded
           ~key:id
           ~data:{ value with state; planning_admission = State.admission state };
      Eio.Condition.broadcast value.planning_changed
    in
    let during_publication f =
      publishing_write := true;
      Exn.protect
        ~finally:(fun () -> publishing_write := false)
        ~f:(fun () -> await_publication (start_worker_job f))
    in
    let during_history_publication workspace value f =
      let ready, notify = Eio.Promise.create () in
      let generation = !(value.history_generation) in
      history_publication := Some (workspace, generation, ready);
      Exn.protect
        ~finally:(fun () -> history_publication := None)
        ~f:(fun () ->
          during_publication (fun () -> f ~on_before_publish:(Eio.Promise.resolve notify)))
    in
    (* The dispatcher owns admission and the FIFO of workspaces awaiting a
       flush. Each queued workspace has one entry, even across exact retries. *)
    let buffered_workspaces = Doubly_linked.create () in
    let buffered_entries = ref String.Map.empty in
    let buffered_ready = Eio.Condition.create () in
    let buffered_bytes = ref 0 in
    let max_buffered_bytes = 64 * 1024 * 1024 in
    let active_buffered_flush = ref None in
    let update_buffered workspace bytes =
      match Map.find !buffered_entries workspace with
      | None ->
        if bytes > 0
        then (
          let elt = Doubly_linked.insert_last buffered_workspaces workspace in
          buffered_entries := Map.set !buffered_entries ~key:workspace ~data:(elt, bytes);
          buffered_bytes := !buffered_bytes + bytes;
          Eio.Condition.broadcast buffered_ready)
      | Some (elt, previous_bytes) ->
        buffered_bytes := !buffered_bytes - previous_bytes + bytes;
        if bytes > 0
        then
          buffered_entries := Map.set !buffered_entries ~key:workspace ~data:(elt, bytes)
        else (
          Doubly_linked.remove buffered_workspaces elt;
          buffered_entries := Map.remove !buffered_entries workspace)
    in
    let publish_history_result value result =
      Result.map result ~f:(fun published ->
        if published then Eio.Condition.broadcast value.history_changed)
    in
    let log_history_flush = function
      | Ok () -> ()
      | Error error -> diagnostic (Json.canonical (Problem.to_json error) ^ "\n")
    in
    let finish_background_flush active =
      let outcome =
        match Eio.Promise.await active.persisted with
        | Ok outcome -> outcome
        | Error (exn, backtrace) -> Stdlib.Printexc.raise_with_backtrace exn backtrace
      in
      let result, remaining_bytes =
        worker (fun () ->
          Store.finish_buffered_history_flush active.value.store active.plan outcome)
      in
      active_buffered_flush := None;
      (* A subsequent group for this workspace goes to the back of the queue. *)
      update_buffered active.workspace 0;
      update_buffered active.workspace remaining_bytes;
      Eio.Promise.resolve active.timer ();
      publish_history_result active.value result
    in
    let start_background_flush workspace value timer =
      match worker (fun () -> Store.start_buffered_history_flush value.store) with
      | Error error ->
        update_buffered workspace 0;
        Eio.Promise.resolve timer ();
        log_history_flush (Error error)
      | Ok None ->
        update_buffered workspace 0;
        Eio.Promise.resolve timer ()
      | Ok (Some plan) ->
        let persisted, notify = Eio.Promise.create () in
        active_buffered_flush := Some { workspace; value; plan; persisted; timer };
        (* The I/O worker receives only the immutable file plan. A lifecycle
           barrier can await [persisted] directly before closing the root. *)
        Eio.Fiber.fork ~sw (fun () ->
          let failure exn = Error (exn, Stdlib.Printexc.get_raw_backtrace ()) in
          let result =
            try
              Eio.Executor_pool.submit_exn buffered_writer ~weight:1. (fun () ->
                try Ok (Session_store.Buffered_flush.persist plan) with
                | exn -> failure exn)
            with
            | exn -> failure exn
          in
          (* Resolve even when the worker failed unexpectedly. A protected
             lifecycle barrier may already be waiting on this outcome. *)
          Eio.Promise.resolve notify result;
          (* A nonempty FIFO already guarantees another dispatcher turn. *)
          if Eio.Stream.is_empty requests
          then Eio.Stream.add requests Wake_buffered_history)
    in
    let flush_buffered workspace value =
      let active_result =
        match !active_buffered_flush with
        | Some active when String.equal active.workspace workspace ->
          finish_background_flush active
        | None | Some _ -> Ok ()
      in
      Result.bind active_result ~f:(fun () ->
        if not (Map.mem !buffered_entries workspace)
        then Ok ()
        else (
          let result =
            during_history_publication workspace value (fun ~on_before_publish ->
              Store.flush_buffered_history value.store ~on_before_publish ())
          in
          update_buffered workspace 0;
          publish_history_result value result))
    in
    let drain_buffered () =
      Doubly_linked.to_list buffered_workspaces
      |> List.fold ~init:(Ok ()) ~f:(fun first_failure workspace ->
        match flush_buffered workspace (get_loaded workspace), first_failure with
        | Error error, Ok () -> Error error
        | (Ok () | Error _), previous -> previous)
    in
    Eio.Fiber.fork_daemon ~sw (fun () ->
      let rec loop () =
        if not (Atomic.get stopping)
        then (
          if Doubly_linked.is_empty buffered_workspaces
          then Eio.Condition.await_no_mutex buffered_ready;
          Eio.Time.Mono.sleep (Eio.Stdenv.mono_clock env) 0.01;
          let rec flush remaining =
            if remaining > 0 && not (Atomic.get stopping)
            then (
              let done_, resolver = Eio.Promise.create () in
              Eio.Stream.add requests (Flush_buffered_history resolver);
              Eio.Promise.await done_;
              flush (remaining - 1))
          in
          flush (Doubly_linked.length buffered_workspaces);
          loop ())
        else `Stop_daemon
      in
      loop ());
    let retention id =
      Option.value
        (Map.find !registry_state.retention id)
        ~default:Retention_control.default
    in
    let save_retention id control =
      save_registry
        { !registry_state with
          retention = Map.set !registry_state.retention ~key:id ~data:control
        }
    in
    let time_ms () = Int64.of_float (Eio.Time.now (Eio.Stdenv.clock env) *. 1000.) in
    let configure_retention_policy id value (previous : Retention_policy.t) fields =
      let policy = Api_codec.decode Retention_policy.codec fields |> Disk.unwrap in
      let destination =
        match Json.optional fields "destination" with
        | None -> previous.destination
        | Some _ -> Option.map policy.destination ~f:canonical_root
      in
      if not (Option.equal String.equal previous.destination destination)
      then (
        if
          Option.is_some previous.destination
          && (State.has_ticket_archive value.state
              || worker (fun () -> Store.history_capture value.store)
                 |> Disk.unwrap
                 |> Session_store.Capture.cold_sessions
                 |> Fn.non Set.is_empty)
        then Json.fail Conflict "archive destination is bound to retained cold data";
        Option.iter destination ~f:(ensure_disjoint ~archive_for:id ~key:""));
      Retention_policy.with_destination policy destination |> Disk.unwrap
    in
    let pressure value policy ~was_active =
      let storage =
        worker (fun () -> Store.cached_admission value.store) |> Disk.unwrap
      in
      Retention_policy.pressure policy ~was_active (value.planning_admission @ storage)
    in
    let inspect_space path = Platform.Filesystem_space.inspect ~fs ~path |> Result.ok in
    let preview ?cohort value policy ~forced ~was_active =
      let pressure = pressure value policy ~was_active in
      let now_unix_ms = time_ms () in
      let cutoff_unix_ms = Retention_policy.cutoff_unix_ms policy ~now_unix_ms in
      worker (fun () ->
        let open Result.Let_syntax in
        let%bind history = Store.history_capture value.store in
        let%map tickets =
          Store.ticket_retention_candidates value.store ~state:value.state ~cutoff_unix_ms
        in
        Retention_preview.create
          ?cohort
          policy
          ~forced
          ~pressure
          ~now_unix_ms
          ~state:value.state
          ~history
          ~tickets
          ~source_space:(inspect_space (Store.root value.store))
          ~destination_space:(Option.bind policy.destination ~f:inspect_space))
      |> Disk.unwrap
    in
    let update_job id job phase result =
      let control = retention id in
      save_retention
        id
        { control with job = Some { job with Retention_control.phase; result } }
    in
    let active_pressure = ref String.Set.empty in
    let retry_after = ref String.Map.empty in
    let last_pressure_probe = ref None in
    let retention_tick_queued = ref false in
    let retention_retry_interval = Mtime.Span.of_uint64_ns 60_000_000_000L in
    let resume_archive id (job : Retention_control.job) =
      let value = get_loaded id in
      let policy = (retention id).policy in
      let inspect (job : Retention_control.job) =
        preview
          ?cohort:job.cohort
          (get_loaded id)
          policy
          ~forced:(not job.automatic)
          ~was_active:true
      in
      let release () =
        Atomic.set archive_draining None;
        active_archive := None;
        Eio.Condition.broadcast archive_changed
      in
      let on_error error =
        Option.iter (retention id).job ~f:(fun current ->
          if String.equal current.id job.id
          then update_job id current Failed (Problem.to_json error))
      in
      let is_detached = ref false in
      let start destination =
        flush_buffered id (get_loaded id) |> Disk.unwrap;
        worker (fun () -> Store.reclaim_history_archive value.store) |> Disk.unwrap;
        let plan = inspect job in
        let sessions = Retention_preview.sessions plan in
        let tickets = Retention_preview.tickets plan in
        let job =
          match job.cohort with
          | Some _ -> job
          | None when Set.is_empty sessions && List.is_empty tickets -> job
          | None ->
            let cohort =
              { Retention_control.sessions
              ; tickets =
                  Id.Ticket.Map.of_alist_exn
                    (List.map tickets ~f:(fun c ->
                       c.Ticket_retention.Candidate.ticket, c.revision))
              }
            in
            let job = { job with cohort = Some cohort } in
            save_retention id { (retention id) with job = Some job };
            job
        in
        if Set.is_empty sessions && List.is_empty tickets
        then update_job id job Completed (Retention_preview.to_json plan)
        else (
          let history_plan =
            if Set.is_empty sessions
            then None
            else
              worker (fun () ->
                Store.prepare_history_archive
                  value.store
                  ~destination
                  ~sessions
                  ~max_bytes:policy.max_bytes)
              |> Disk.unwrap
          in
          let publish_tickets () =
            let live = get_loaded id in
            let milliseconds = time_ms () in
            let cutoff_unix_ms =
              Retention_policy.cutoff_unix_ms policy ~now_unix_ms:milliseconds
            in
            let timestamp =
              Time_ns.of_span_since_epoch
                (Time_ns.Span.of_int63_ns
                   (Int63.of_int64_exn Int64.(milliseconds * 1_000_000L)))
              |> Time_ns.to_string_utc
            in
            if List.is_empty tickets
            then `Null
            else (
              let state, report =
                worker (fun () ->
                  Store.archive_tickets
                    live.store
                    ~state:live.state
                    ~destination
                    ~candidates:tickets
                    ~cutoff_unix_ms
                    ~actor:job.actor
                    ~timestamp)
                |> Disk.unwrap
              in
              publish_state id live state;
              Ticket_retention.Report.to_json report)
          in
          let finish history =
            let tickets = publish_tickets () in
            update_job
              id
              job
              Completed
              (Json.obj [ "history", history; "tickets", tickets ])
          in
          match history_plan with
          | None -> finish `Null
          | Some snapshot ->
            Atomic.set archive_draining None;
            is_detached := true;
            Eio.Fiber.fork ~sw (fun () ->
              let copied =
                try
                  Ok
                    (Eio.Domain_manager.run (Eio.Stdenv.domain_mgr env) (fun () ->
                       Session_store.Cold.copy snapshot))
                with
                | exn -> Error (exn, Stdlib.Printexc.get_raw_backtrace ())
              in
              Atomic.set archive_draining (Some id);
              await_archive_readers id;
              Eio.Stream.add
                requests
                (Retention_finished
                   (fun () ->
                     Exn.protect ~finally:release ~f:(fun () ->
                       let result =
                         Json.decode (fun () ->
                           let staged =
                             match copied with
                             | Ok copied -> Disk.unwrap copied
                             | Error (exn, backtrace) ->
                               Stdlib.Printexc.raise_with_backtrace exn backtrace
                           in
                           flush_buffered id (get_loaded id) |> Disk.unwrap;
                           let latest = inspect job in
                           if
                             not
                               (Retention_preview.reserve_available latest
                                && Set.is_subset
                                     sessions
                                     ~of_:(Retention_preview.eligible_sessions latest)
                                && List.for_all tickets ~f:(fun c ->
                                  Set.mem
                                    (Retention_preview.eligible_tickets latest)
                                    c.Ticket_retention.Candidate.ticket))
                           then
                             Json.fail
                               Conflict
                               "eligibility, capacity or free space changed; preview \
                                again";
                           let live = get_loaded id in
                           let history =
                             worker (fun () ->
                               Store.publish_history_archive
                                 live.store
                                 snapshot
                                 staged
                                 ~validate:ignore)
                             |> Disk.unwrap
                           in
                           rotate_history_generation live;
                           finish history)
                       in
                       Result.iter_error result ~f:on_error)))))
      in
      let reserve () =
        let destination =
          match policy.destination with
          | None -> Json.fail Invalid_argument "configure an archive destination"
          | Some directory -> canonical_root directory
        in
        ensure_disjoint ~archive_for:id ~key:"" destination;
        active_archive := Some { workspace = id; destination };
        Atomic.set archive_draining (Some id);
        let start () =
          Exn.protect
            ~finally:(fun () -> if not !is_detached then release ())
            ~f:(fun () ->
              if not (Atomic.get stopping || !registry_failed)
              then
                Result.iter_error (Json.decode (fun () -> start destination)) ~f:on_error)
        in
        if Map.mem !history_pins id || has_export_pin id
        then
          Eio.Fiber.fork ~sw (fun () ->
            await_archive_readers id;
            Eio.Stream.add requests (Retention_finished start))
        else start ()
      in
      Result.iter_error (Json.decode reserve) ~f:on_error
    in
    let retention_tick () =
      if Option.is_none !active_archive && not (Atomic.get stopping || !registry_failed)
      then (
        let candidates =
          Map.to_alist !registry_state.retention
          |> List.filter_map ~f:(fun (id, c) ->
            Option.map (Map.find !loaded id) ~f:(fun value -> id, c, value))
        in
        let queued =
          List.find_map candidates ~f:(fun (id, control, _) ->
            Option.bind control.job ~f:(fun job ->
              Option.some_if (Retention_control.equal_phase job.phase Queued) (id, job)))
        in
        match queued with
        | Some (id, job) -> resume_archive id job
        | None ->
          let observed = now () in
          let eligible (id, (control : Retention_control.t), _) =
            control.policy.enabled
            && Option.is_some control.policy.destination
            && Option.value_map
                 (Map.find !retry_after id)
                 ~default:true
                 ~f:(fun started ->
                   Mtime.Span.compare
                     (Mtime.span started observed)
                     retention_retry_interval
                   >= 0)
          in
          (* Probe one workspace per turn, wrapping after the last workspace. A tick
             does bounded disk work even when many workspaces are configured. *)
          let candidate =
            match !last_pressure_probe with
            | None -> List.find candidates ~f:eligible
            | Some last ->
              (match
                 List.find candidates ~f:(fun ((id, _, _) as candidate) ->
                   String.compare id last > 0 && eligible candidate)
               with
               | Some _ as found -> found
               | None -> List.find candidates ~f:eligible)
          in
          Option.iter candidate ~f:(fun (id, control, value) ->
            last_pressure_probe := Some id;
            let p =
              pressure value control.policy ~was_active:(Set.mem !active_pressure id)
            in
            if p.history || p.tickets
            then (
              active_pressure := Set.add !active_pressure id;
              retry_after := Map.set !retry_after ~key:id ~data:observed;
              let job =
                { Retention_control.id =
                    Json.hash (id ^ ":" ^ Int64.to_string (time_ms ()))
                ; actor = Id.Actor.of_string "retention" |> Disk.unwrap
                ; automatic = true
                ; phase = Queued
                ; cohort = None
                ; result = `Null
                }
              in
              save_retention id { control with job = Some job };
              resume_archive id job)
            else active_pressure := Set.remove !active_pressure id))
    in
    let decode_history_command value ~method_ ~params ~observed_unix_ms =
      let identity, parameters = Mutation_request.of_params params |> Disk.unwrap in
      let actor = identity.actor
      and run = identity.run in
      let key, request_hash = Registry.request ~method_ ~params |> Disk.unwrap in
      let command =
        History_command.decode
          ~durability:history_durability
          ~now_unix_ms:observed_unix_ms
          ~workspace:(State.workspace value.state)
          ~actor
          ?run
          ~method_
          ~params:parameters
          ()
        |> Disk.unwrap
      in
      actor, run, key, request_hash, command
    in
    (* Only an open planning I/O window can advance volatile history off the
       ordinary dispatcher. All queue state below belongs to the service domain.
       Disk-required requests stay at the head until the normal owner serves them. *)
    let waiting_appends = String.Table.create () in
    let history_barriers = ref String.Map.empty in
    let history_barrier request =
      let method_ = Json.text (Json.field request "method") in
      match method_ with
      | "session.create"
      | "session.archive"
      | "workspace.retention_run"
      | "workspace.ticket_archive" ->
        (match
           Option.bind (Json.optional request "params") ~f:(fun params ->
             Json.optional params "workspace_id")
         with
         | Some (`String id) -> Some id
         | _ -> None)
      | _ -> None
    in
    let adjust_history_barrier request delta =
      Option.iter (history_barrier request) ~f:(fun workspace ->
        history_barriers
        := Map.change !history_barriers workspace ~f:(fun previous ->
             let count = Option.value previous ~default:0 + delta in
             Option.some_if (count > 0) count))
    in
    let window_allowed workspace =
      Int.equal !pending_scope_changes 0
      && (not (Atomic.get stopping || Map.mem !history_barriers workspace))
      && (not
            (Option.exists !active_archive ~f:(fun job ->
               String.equal job.workspace workspace)))
      &&
      match !active_buffered_flush with
      | Some flush when String.equal flush.workspace workspace ->
        (match Eio.Promise.peek flush.persisted with
         | Some (Error _ | Ok (Error _)) -> false
         | None | Some (Ok (Ok _)) -> true)
      | None | Some _ -> true
    in
    let planning_window = ref None in
    let promote_appends workspace window =
      if window_allowed workspace
      then
        Option.iter (Hashtbl.find waiting_appends workspace) ~f:(fun queue ->
          let rec drain () =
            match Doubly_linked.first queue with
            | Some accept when accept window -> drain ()
            | Some _ | None -> ()
          in
          drain ())
    in
    let during_planning_publication workspace f =
      match history_durability with
      | Durable -> during_publication (fun () -> f None)
      | Buffered ->
        let opened, notify = Eio.Promise.create () in
        planning_window := Some (workspace, opened);
        Eio.Fiber.fork ~sw (fun () ->
          Option.iter (Eio.Promise.await opened) ~f:(promote_appends workspace));
        Exn.protect
          ~finally:(fun () ->
            planning_window := None;
            if not (Eio.Promise.is_resolved opened) then Eio.Promise.resolve notify None)
          ~f:(fun () ->
            during_publication (fun () ->
              f (Some (fun window -> Eio.Promise.resolve notify (Some window)))))
    in
    let try_buffered_append workspace window request =
      let result =
        Json.decode (fun () ->
          let method_, params = validate_request request in
          let value = get_loaded workspace in
          let observed_unix_ms = time_ms () in
          let actor, run, key, request_hash, command =
            decode_history_command value ~method_ ~params ~observed_unix_ms
          in
          match command with
          | Append { session; inputs; durability = Buffered }
            when List.is_empty (History_command.resource_versions command) ->
            Option.map
              (Session_store.Buffer_admission.try_append
                 window
                 ~session
                 ~actor
                 ?run
                 ~now_unix_ms:observed_unix_ms
                 ~inputs
                 ~key
                 ~request_hash
                 ~available_bytes:(max_buffered_bytes - !buffered_bytes)
                 ())
              ~f:(fun result ->
                let response, bytes = Disk.unwrap result in
                update_buffered workspace bytes;
                History_api.mutation_result ~method_ response)
          | Create _ | Archive _ | Append _ -> None)
      in
      match result with
      | Ok response -> Option.map response ~f:Result.return
      | Error problem -> Some (Error problem)
    in
    let dispatch request =
      Json.decode (fun () ->
        let method_, params = validate_request request in
        let get key = Json.field params key in
        let observed_unix_ms =
          Int64.of_float (Eio.Time.now (Eio.Stdenv.clock env) *. 1000.)
        in
        let administrative_request () =
          Administration_api.Request.decode ~method_ ~params |> Disk.unwrap
        in
        let administrative_result value =
          Administration_api.validate_result ~method_ value;
          value
        in
        match method_ with
        | method_ when reads_published_state method_ ->
          let value = get_loaded (Json.text (get "workspace_id")) in
          State.query ~now_unix_ms:observed_unix_ms value.state ~method_ ~params
          |> Disk.unwrap
        | method_ when String.equal method_ (Api_method.name Daemon_methods.shutdown) ->
          Api_method.invoke Daemon_methods.shutdown ~params ~f:(fun () ->
            Result.map (drain_buffered ()) ~f:(fun () -> true))
          |> Disk.unwrap
        | method_ when String.equal method_ (Api_method.name Daemon_methods.initialize) ->
          Api_method.invoke Daemon_methods.initialize ~params ~f:(fun () ->
            Ok (Daemon_methods.Initialization.current ()))
          |> Disk.unwrap
        | "daemon.health" | "workspace.list" ->
          ignore (administrative_request () : Administration_api.Request.t);
          Administration_wire.Health.capture
            !registry_state
            ~registry_requires_restart:!registry_failed
            ~active_exports:(Map.length !active_exports)
            ~workspace_status:(fun workspace ->
              let id = Id.Workspace.to_string workspace in
              ( Option.map (Map.find !loaded id) ~f:(fun v -> State.name v.state)
              , Option.map (Map.find !loaded id) ~f:(fun v -> State.archived v.state)
              , Map.mem !loaded id
              , Map.find !failures id
              , Option.bind (Map.find !loaded id) ~f:(fun value ->
                  match worker (fun () -> Store.cached_admission value.store) with
                  | Error _ -> None
                  | Ok storage ->
                    Some
                      (Admission.Summary.create (value.planning_admission @ storage)
                       |> Disk.unwrap)) ))
          |> Api_codec.encode Administration_wire.Health.codec
          |> Disk.unwrap
        | "workspace.retention_status" ->
          let id = Json.text (get "workspace_id") in
          ignore (get_loaded id : loaded);
          Retention_control.to_json (retention id)
        | "workspace.retention_preview" ->
          let id = Json.text (get "workspace_id") in
          Retention_preview.to_json
            (preview (get_loaded id) (retention id).policy ~forced:true ~was_active:false)
        | "workspace.ticket_archive" ->
          let id = Json.text (get "workspace_id") in
          let value = get_loaded id in
          let destination =
            match (retention id).policy.destination with
            | None -> Json.fail Not_found "archive destination is not configured"
            | Some dir -> dir
          in
          let ticket = Id.Ticket.t_of_jsonaf (get "ticket_id") in
          worker (fun () ->
            Store.read_ticket_archive value.store ~state:value.state ~destination ~ticket)
          |> Disk.unwrap
        | "workspace.retention_configure" | "workspace.retention_run" ->
          let id = Json.text (get "workspace_id") in
          let key, request_hash = Registry.request ~method_ ~params |> Disk.unwrap in
          (match Map.find !registry_state.receipts key with
           | Some receipt ->
             if not (String.equal receipt.request_hash request_hash)
             then Json.fail Idempotency_conflict "mutation identity already used";
             receipt.response
           | None ->
             let value = get_loaded id in
             if
               Map.mem !registry_state.restores key || Map.mem !registry_state.creates key
             then Json.fail Idempotency_conflict "mutation identity reserved";
             let control = retention id in
             if
               Option.exists control.job ~f:(fun job ->
                 Retention_control.equal_phase job.phase Queued)
             then Json.fail Conflict "archive job in progress";
             let candidate, response =
               if String.equal method_ "workspace.retention_configure"
               then (
                 let policy =
                   configure_retention_policy id value control.policy (get "policy")
                 in
                 let updated = { control with policy } in
                 updated, Retention_control.to_json updated)
               else (
                 if
                   (not control.policy.enabled)
                   || Option.is_none control.policy.destination
                 then
                   Json.fail
                     Invalid_argument
                     "enable retention and configure an archive destination first";
                 let job =
                   { Retention_control.id = request_hash
                   ; actor = Id.Actor.t_of_jsonaf (get "actor_id")
                   ; automatic = false
                   ; phase = Queued
                   ; cohort = None
                   ; result = `Null
                   }
                 in
                 { control with job = Some job }, Retention_control.job_json job)
             in
             save_registry
               { !registry_state with
                 retention = Map.set !registry_state.retention ~key:id ~data:candidate
               ; receipts =
                   Map.set
                     !registry_state.receipts
                     ~key
                     ~data:{ Registry.Receipt.request_hash; response }
               };
             retry_after := Map.remove !retry_after id;
             active_pressure := Set.remove !active_pressure id;
             response)
        | "workspace.receipt" ->
          let identity =
            match administrative_request () with
            | Workspace_receipt identity -> identity
            | _ -> failwith "workspace receipt request differs"
          in
          let value = get_loaded (Id.Workspace.to_string identity.workspace) in
          let key = Mutation_request.key identity in
          (match
             worker (fun () -> Store.lookup_receipt value.store ~key) |> Disk.unwrap
           with
           | None -> Administration_wire.Receipt.Absent
           | Some r ->
             Administration_wire.Receipt.planning
               ~request_hash:r.request_hash
               ~response:r.response)
          |> Api_codec.encode Administration_wire.Receipt.planning_codec
          |> Disk.unwrap
        | "registry.receipt" ->
          let identity =
            match administrative_request () with
            | Registry_receipt identity -> identity
            | _ -> failwith "registry receipt request differs"
          in
          Administration_wire.Receipt.registry
            !registry_state
            ~key:(Administration_api.Identity.key identity)
          |> Api_codec.encode Administration_wire.Receipt.codec
          |> Disk.unwrap
        | "restore.cancel" ->
          let target =
            match administrative_request () with
            | Restore_cancel { target; _ } -> target
            | _ -> failwith "restore cancellation request differs"
          in
          let key, request_hash = Registry.request ~method_ ~params |> Disk.unwrap in
          let target_key = Administration_api.Identity.key target in
          (match Map.find !registry_state.receipts key with
           | Some receipt ->
             if not (String.equal receipt.request_hash request_hash)
             then
               Json.fail
                 Idempotency_conflict
                 "administrative mutation ID reused with different content";
             receipt.response
           | None ->
             if
               Map.mem !registry_state.creates key || Map.mem !registry_state.restores key
             then Json.fail Idempotency_conflict "cancel requires a fresh mutation ID";
             let plan =
               match Map.find !registry_state.restores target_key with
               | Some plan -> plan
               | None -> Json.fail Not_found "pending restore not found"
             in
             worker (fun () ->
               Disk.protect (fun () ->
                 List.iter plan.targets ~f:(fun target ->
                   match Eio.Path.kind ~follow:false Eio.Path.(fs / target.root) with
                   | `Not_found -> ()
                   | _ ->
                     Json.fail
                       Conflict
                       "restore has an installed or occupied target; complete the \
                        original retry")))
             |> Disk.unwrap;
             let canceled =
               Api_codec.encode Administration_wire.Restore.codec Canceled |> Disk.unwrap
             in
             Administration_api.validate_result ~method_:"workspace.restore" canceled;
             let response = administrative_result canceled in
             let receipts =
               Map.set
                 !registry_state.receipts
                 ~key:target_key
                 ~data:
                   { Registry.Receipt.request_hash = plan.request_hash
                   ; response = canceled
                   }
               |> Map.set ~key ~data:{ Registry.Receipt.request_hash; response }
             in
             save_registry
               { !registry_state with
                 restores = Map.remove !registry_state.restores target_key
               ; receipts
               };
             response)
        | "workspace.restore" | "daemon.restore_all" ->
          let restore_request = administrative_request () in
          let source =
            match restore_request with
            | Workspace_restore { directory; _ } | Restore_all { directory; _ } ->
              directory
            | _ -> failwith "restore request differs"
          in
          let restore_response plan =
            Administration_wire.Restore.of_plan plan
            |> Api_codec.encode Administration_wire.Restore.codec
            |> Disk.unwrap
            |> administrative_result
          in
          let key, request_hash = Registry.request ~method_ ~params |> Disk.unwrap in
          let check_hash previous =
            if not (String.equal previous request_hash)
            then
              Json.fail
                Idempotency_conflict
                "administrative mutation ID reused with different content"
          in
          (match Map.find !registry_state.receipts key with
           | Some receipt ->
             check_hash receipt.request_hash;
             receipt.response
           | None ->
             if Map.mem !registry_state.creates key
             then Json.fail Idempotency_conflict "mutation ID reserved by creation";
             let secure_token () =
               let bytes = Cstruct.create 32 in
               Eio.Flow.read_exact (Eio.Stdenv.secure_random env) bytes;
               Json.hash (Cstruct.to_string bytes)
             in
             let plan, response =
               match Map.find !registry_state.restores key with
               | Some plan ->
                 check_hash plan.request_hash;
                 plan, restore_response plan
               | None ->
                 let targets =
                   match restore_request with
                   | Workspace_restore { root; _ } ->
                     let root = canonical_root root in
                     [ worker (fun () -> Restore.inspect ~fs ~source ~root) |> Disk.unwrap
                     ]
                   | Restore_all { roots; _ } ->
                     let roots =
                       String.Map.of_alist_exn
                         (List.map roots ~f:(fun (id, root) ->
                            Id.Workspace.to_string id, canonical_root root))
                     in
                     worker (fun () -> Restore.inspect_all ~fs ~source ~roots)
                     |> Disk.unwrap
                   | _ -> failwith "restore request differs"
                 in
                 let plan =
                   { Restore_plan.request_hash; token = secure_token (); targets }
                 in
                 Restore_plan.validate plan;
                 List.iteri targets ~f:(fun index target ->
                   if
                     List.exists
                       (List.drop targets (index + 1))
                       ~f:(fun other ->
                         overlaps target.Restore_plan.Target.root other.root)
                   then Json.fail Conflict "restore roots overlap");
                 List.iter targets ~f:(fun target ->
                   ensure_disjoint ~key target.Restore_plan.Target.root;
                   let id =
                     Id.Workspace.to_string target.Restore_plan.Target.capture.workspace
                   in
                   if
                     Map.mem !registry_state.registrations id
                     || Map.exists !registry_state.registrations ~f:(fun r ->
                       String.equal r.root target.root)
                     || Map.exists !registry_state.creates ~f:(fun r ->
                       String.equal r.root target.root
                       || Id.Workspace.equal r.workspace target.capture.workspace)
                     || Map.exists !registry_state.restores ~f:(fun plan ->
                       List.exists plan.targets ~f:(fun other ->
                         String.equal other.root target.root
                         || Id.Workspace.equal
                              other.capture.workspace
                              target.capture.workspace))
                   then
                     Json.fail
                       Conflict
                       "restore identity or root already registered or reserved";
                   worker (fun () ->
                     Disk.protect (fun () ->
                       let root = Eio.Path.(fs / target.root) in
                       (match Eio.Path.kind ~follow:false root with
                        | `Not_found -> ()
                        | _ -> Json.fail Conflict "restore requires a fresh root");
                       match Eio.Path.split root with
                       | Some (parent, _) ->
                         (match Eio.Path.kind ~follow:false parent with
                          | `Directory -> ()
                          | _ ->
                            Json.fail
                              Invalid_argument
                              "restore parent must be an existing real directory")
                       | None -> Json.fail Invalid_argument "restore path has no parent"))
                   |> Disk.unwrap);
                 let response = restore_response plan in
                 save_registry
                   { !registry_state with
                     restores = Map.set !registry_state.restores ~key ~data:plan
                   };
                 plan, response
             in
             let attempt = secure_token () in
             let installed =
               worker (fun () -> Restore.install plan ~sw:worker_sw ~fs ~attempt)
               |> Disk.unwrap
             in
             let registrations =
               List.fold
                 installed
                 ~init:!registry_state.registrations
                 ~f:(fun registrations { Restore.Installed.target; name } ->
                   Map.set
                     registrations
                     ~key:(Id.Workspace.to_string target.capture.workspace)
                     ~data:
                       { Registry.Registration.root = target.root
                       ; known_name = name
                       ; is_open = false
                       ; known_head = target.capture.head
                       ; known_history_head = target.capture.history_head
                       })
             in
             save_registry
               { !registry_state with
                 registrations
               ; restores = Map.remove !registry_state.restores key
               ; receipts =
                   Map.set
                     !registry_state.receipts
                     ~key
                     ~data:{ Registry.Receipt.request_hash; response }
               };
             response)
        | "workspace.create"
        | "workspace.register"
        | "workspace.open"
        | "workspace.close"
        | "workspace.unregister" ->
          let lifecycle_request = administrative_request () in
          let key, request_hash = Registry.request ~method_ ~params |> Disk.unwrap in
          let verify_hash previous =
            if not (String.equal previous request_hash)
            then
              Json.fail
                Idempotency_conflict
                "administrative mutation ID reused with different content"
          in
          (match Map.find !registry_state.receipts key with
           | Some receipt ->
             verify_hash receipt.request_hash;
             receipt.response
           | None ->
             if Map.mem !registry_state.restores key
             then Json.fail Idempotency_conflict "mutation ID reserved by restore";
             Option.iter (Map.find !registry_state.creates key) ~f:(fun intent ->
               verify_hash intent.request_hash);
             let complete registrations response =
               let response = administrative_result response in
               let candidate =
                 { Registry.registrations
                 ; retention =
                     Map.filter_keys !registry_state.retention ~f:(Map.mem registrations)
                 ; exports = !registry_state.exports
                 ; restores = !registry_state.restores
                 ; creates = Map.remove !registry_state.creates key
                 ; receipts =
                     Map.set
                       !registry_state.receipts
                       ~key
                       ~data:{ Registry.Receipt.request_hash; response }
                 }
               in
               save_registry candidate;
               response
             in
             let registration id =
               match Map.find !registry_state.registrations id with
               | Some r -> r
               | None -> Json.fail Not_found "workspace not registered"
             in
             (match method_ with
              | "workspace.create" | "workspace.register" ->
                let root =
                  match lifecycle_request with
                  | Workspace_create { root; _ } | Workspace_register { root; _ } ->
                    canonical_root root
                  | _ -> failwith "workspace root request differs"
                in
                ensure_disjoint ~key root;
                if
                  Map.exists !registry_state.registrations ~f:(fun r ->
                    String.equal r.root root)
                then Json.fail Conflict "root already registered";
                if
                  Map.existsi !registry_state.creates ~f:(fun ~key:other ~data:r ->
                    (not (String.equal other key)) && String.equal r.root root)
                then Json.fail Conflict "root reserved by pending creation";
                if
                  Map.exists !registry_state.restores ~f:(fun plan ->
                    List.exists plan.targets ~f:(fun target ->
                      String.equal target.root root))
                then Json.fail Conflict "root reserved by pending restore";
                if String.equal method_ "workspace.create"
                then (
                  let workspace =
                    match lifecycle_request with
                    | Workspace_create { workspace = Some workspace; _ } -> workspace
                    | Workspace_create { workspace = None; _ } ->
                      (match Map.find !registry_state.creates key with
                       | Some intent -> intent.workspace
                       | None -> Id.Workspace.of_string (fresh_id "ws_") |> Disk.unwrap)
                    | _ -> failwith "workspace creation request differs"
                  in
                  let id = Id.Workspace.to_string workspace in
                  let name =
                    match lifecycle_request with
                    | Workspace_create { name; _ } -> name
                    | _ -> failwith "workspace creation name differs"
                  in
                  ignore
                    (administrative_result
                       (Json.obj [ "workspace_id", Id.Workspace.jsonaf_of_t workspace ])
                     : Jsonaf.t);
                  ignore (State.empty ~workspace ~name |> Disk.unwrap : State.t);
                  if
                    Map.mem !registry_state.registrations id
                    || Map.existsi !registry_state.creates ~f:(fun ~key:other ~data:r ->
                      (not (String.equal other key))
                      && Id.Workspace.equal r.workspace workspace)
                  then Json.fail Conflict "workspace ID already registered or reserved";
                  if
                    Map.exists !registry_state.restores ~f:(fun plan ->
                      List.exists plan.targets ~f:(fun target ->
                        Id.Workspace.equal target.capture.workspace workspace))
                  then Json.fail Conflict "workspace ID reserved by pending restore";
                  let intent =
                    match Map.find !registry_state.creates key with
                    | Some intent -> intent
                    | None ->
                      worker (fun () ->
                        Disk.protect (fun () ->
                          match Eio.Path.kind ~follow:false Eio.Path.(fs / root) with
                          | `Not_found -> ()
                          | _ -> Json.fail Conflict "workspace root already exists"))
                      |> Disk.unwrap;
                      let bytes = Cstruct.create 32 in
                      Eio.Flow.read_exact (Eio.Stdenv.secure_random env) bytes;
                      let token = Json.hash (Cstruct.to_string bytes) in
                      let intent =
                        { Registry.Create_intent.request_hash
                        ; root
                        ; workspace
                        ; name
                        ; token
                        }
                      in
                      save_registry
                        { !registry_state with
                          creates = Map.set !registry_state.creates ~key ~data:intent
                        };
                      intent
                  in
                  worker (fun () ->
                    Store.create ~fs ~root ~workspace ~name ~creation_token:intent.token)
                  |> Disk.unwrap);
                let registry = !registry_state in
                let loaded_workspaces = Map.key_set !loaded in
                let validate store state =
                  let workspace = State.workspace state in
                  let id = Id.Workspace.to_string workspace in
                  if
                    Map.existsi registry.creates ~f:(fun ~key:other ~data:r ->
                      (not (String.equal other key))
                      && Id.Workspace.equal r.workspace workspace)
                  then Json.fail Conflict "workspace ID reserved by pending creation";
                  if
                    Map.exists registry.restores ~f:(fun plan ->
                      List.exists plan.targets ~f:(fun target ->
                        Id.Workspace.equal target.capture.workspace workspace))
                  then Json.fail Conflict "workspace ID reserved by pending restore";
                  Option.iter (Map.find registry.registrations id) ~f:(fun previous ->
                    if previous.is_open || Set.mem loaded_workspaces id
                    then
                      Json.fail
                        Conflict
                        "workspace ID already registered; close before moving";
                    (match Eio.Path.kind ~follow:false Eio.Path.(fs / previous.root) with
                     | `Not_found -> ()
                     | _ ->
                       Json.fail
                         Conflict
                         "previous root still exists; unregister it before selecting a \
                          copy");
                    check_known store previous)
                in
                let store, state = open_root ~validate root in
                let id = Id.Workspace.to_string (State.workspace state) in
                let result =
                  Json.decode (fun () ->
                    let known_head =
                      Option.bind (Map.find registry.registrations id) ~f:(fun previous ->
                        previous.known_head)
                    in
                    let response = Json.obj [ "workspace_id", Json.string id ] in
                    complete
                      (Map.set
                         !registry_state.registrations
                         ~key:id
                         ~data:
                           { Registry.Registration.root
                           ; known_name = State.name state
                           ; is_open = true
                           ; known_head
                           ; known_history_head =
                               worker (fun () -> Store.history_capture store)
                               |> Disk.unwrap
                               |> Session_store.Capture.head
                           })
                      response)
                in
                (match result with
                 | Error error ->
                   worker (fun () -> Store.close store);
                   raise (Json.Decode_error error)
                 | Ok response ->
                   loaded := Map.set !loaded ~key:id ~data:(loaded_capture ~store ~state);
                   failures := Map.remove !failures id;
                   response)
              | "workspace.open" ->
                let id =
                  match lifecycle_request with
                  | Workspace_open { workspace; _ } -> Id.Workspace.to_string workspace
                  | _ -> failwith "workspace open request differs"
                in
                if Map.mem !loaded id then Json.fail Conflict "workspace already open";
                let r = registration id in
                let store, state =
                  open_root ~validate:(validate_registration ~id r) r.root
                in
                let result =
                  Json.decode (fun () ->
                    complete
                      (Map.set
                         !registry_state.registrations
                         ~key:id
                         ~data:{ r with is_open = true; known_name = State.name state })
                      (Json.obj [ "opened", `True ]))
                in
                (match result with
                 | Error error ->
                   worker (fun () -> Store.close store);
                   raise (Json.Decode_error error)
                 | Ok response ->
                   loaded := Map.set !loaded ~key:id ~data:(loaded_capture ~store ~state);
                   failures := Map.remove !failures id;
                   response)
              | "workspace.close" | "workspace.unregister" ->
                let id =
                  match lifecycle_request with
                  | Workspace_close { workspace; _ }
                  | Workspace_unregister { workspace; _ } ->
                    Id.Workspace.to_string workspace
                  | _ -> failwith "workspace close request differs"
                in
                ensure_unpinned id;
                let r = registration id in
                let value = Map.find !loaded id in
                Option.iter value ~f:(fun value -> flush_buffered id value |> Disk.unwrap);
                let known_head =
                  match value with
                  | None -> r.known_head
                  | Some v -> worker (fun () -> Store.head v.store)
                in
                let known_history_head =
                  match value with
                  | None -> r.known_history_head
                  | Some v -> worker (fun () -> Store.known_history_head v.store)
                in
                let known_name =
                  Option.value_map value ~default:r.known_name ~f:(fun v ->
                    State.name v.state)
                in
                Option.iter value ~f:(fun v ->
                  match worker (fun () -> Store.flush_heartbeats v.store) with
                  | Ok () -> ()
                  | Error error ->
                    diagnostic (Json.canonical (Problem.to_json error) ^ "\n"));
                let unregister = String.equal method_ "workspace.unregister" in
                let registrations =
                  if unregister
                  then Map.remove !registry_state.registrations id
                  else
                    Map.set
                      !registry_state.registrations
                      ~key:id
                      ~data:
                        { r with
                          is_open = false
                        ; known_name
                        ; known_head
                        ; known_history_head
                        }
                in
                let response =
                  complete
                    registrations
                    (Json.obj
                       [ (if unregister then "unregistered" else "closed"), `True ])
                in
                Option.iter value ~f:(fun v -> worker (fun () -> Store.close v.store));
                Option.iter value ~f:(fun v ->
                  Planning_indexer.close v.indexer;
                  Eio.Condition.broadcast v.planning_changed;
                  Eio.Condition.broadcast v.history_changed);
                loaded := Map.remove !loaded id;
                failures := Map.remove !failures id;
                response
              | _ -> assert false))
        | "export.verify" ->
          let directory =
            match administrative_request () with
            | Export_verify directory -> directory
            | _ -> failwith "export verification request differs"
          in
          worker (fun () -> Snapshot.verify ~fs ~directory)
          |> Disk.unwrap
          |> Administration_wire.Verification.of_verified
          |> Api_codec.encode Administration_wire.Verification.codec
          |> Disk.unwrap
        | "export.get" ->
          let id =
            match administrative_request () with
            | Export_get id -> id
            | _ -> failwith "export get request differs"
          in
          find_export id |> Api_codec.encode Administration_wire.export_job |> Disk.unwrap
        | "export.list" ->
          (match administrative_request () with
           | Export_list { offset; limit; max_bytes; at_snapshot } ->
             Administration_wire.Export_page.response
               !registry_state
               ~offset
               ~limit
               ~max_bytes
               ~at_snapshot
             |> Disk.unwrap
           | _ -> failwith "export list request differs")
        | "workspace.export" | "daemon.export_all" | "export.cancel" | "export.retry" ->
          let export_request = administrative_request () in
          let key, request_hash = Registry.request ~method_ ~params |> Disk.unwrap in
          (match Map.find !registry_state.receipts key with
           | Some receipt ->
             if not (String.equal receipt.request_hash request_hash)
             then Json.fail Idempotency_conflict "administrative mutation ID reused";
             receipt.response
           | None ->
             if
               Map.mem !registry_state.creates key || Map.mem !registry_state.restores key
             then
               Json.fail Idempotency_conflict "mutation ID belongs to a pending creation";
             let commit_job job =
               let response =
                 Api_codec.encode Administration_wire.export_job job
                 |> Disk.unwrap
                 |> administrative_result
               in
               save_registry
                 { !registry_state with
                   exports = Map.set !registry_state.exports ~key:job.id ~data:job
                 ; receipts =
                     Map.set
                       !registry_state.receipts
                       ~key
                       ~data:{ Registry.Receipt.request_hash; response }
                 };
               response
             in
             if String.equal method_ "export.cancel"
             then (
               let id =
                 match export_request with
                 | Export_cancel { job; _ } -> job
                 | _ -> failwith "export cancellation request differs"
               in
               let job = find_export id in
               let control =
                 match Map.find !active_exports job.id with
                 | None -> Json.fail Conflict "export is not running"
                 | Some control -> control
               in
               if not (Export_job.equal_status job.status Running)
               then Json.fail Conflict "export is not running";
               let next = { job with cancel_requested = true } in
               ignore
                 (administrative_result
                    (Api_codec.encode Administration_wire.export_job next |> Disk.unwrap)
                  : Jsonaf.t);
               if not (Export_run.Control.cancel control)
               then
                 Json.fail Conflict "export has begun publication and cannot be canceled";
               commit_job next)
             else (
               if Map.length !active_exports >= 8
               then Json.fail Conflict "export admission limit is 8 active jobs";
               let job, snapshots =
                 if String.equal method_ "export.retry"
                 then (
                   let id =
                     match export_request with
                     | Export_retry { job; _ } -> job
                     | _ -> failwith "export retry request differs"
                   in
                   let previous = find_export id in
                   if
                     Map.mem !active_exports previous.id
                     || Export_job.equal_status previous.status Completed
                   then Json.fail Conflict "export is active or already completed";
                   let snapshots =
                     List.map previous.captures ~f:(fun captured ->
                       let workspace = Id.Workspace.to_string captured.workspace in
                       require_no_archive workspace;
                       let value = get_loaded workspace in
                       let snapshot =
                         worker (fun () ->
                           Store.capture_at_history
                             value.store
                             ~revision:captured.revision
                             ~history_head:captured.history_head)
                         |> Disk.unwrap
                       in
                       if
                         not
                           (Option.equal
                              String.equal
                              captured.head
                              (Snapshot.head snapshot))
                       then
                         Json.fail Conflict "export retry head no longer matches source";
                       snapshot)
                   in
                   ( { previous with
                       attempt = previous.attempt + 1
                     ; status = Running
                     ; cancel_requested = false
                     ; error = None
                     }
                   , snapshots ))
                 else (
                   let kind =
                     if String.equal method_ "workspace.export"
                     then Export_job.Single
                     else All
                   in
                   let destination =
                     match export_request with
                     | Workspace_export { destination; _ } | Export_all { destination; _ }
                       -> canonical_root destination
                     | _ -> failwith "export destination request differs"
                   in
                   let sources, omitted =
                     match kind with
                     | Single ->
                       let workspace =
                         match export_request with
                         | Workspace_export { workspace; _ } -> workspace
                         | _ -> failwith "workspace export request differs"
                       in
                       [ get_loaded (Id.Workspace.to_string workspace) ], []
                     | All ->
                       let omitted =
                         Map.keys !registry_state.registrations
                         |> List.filter ~f:(fun id -> not (Map.mem !loaded id))
                       in
                       let allow_partial =
                         match export_request with
                         | Export_all { allow_partial; _ } -> allow_partial
                         | _ -> failwith "all workspace export request differs"
                       in
                       if (not allow_partial) && not (List.is_empty omitted)
                       then
                         Json.fail
                           Workspace_closed
                           "complete export-all requires every registered workspace open \
                            and available";
                       ( Map.data !loaded
                       , List.map omitted ~f:(fun id ->
                           Id.Workspace.of_string id |> Disk.unwrap) )
                   in
                   let snapshots =
                     List.map sources ~f:(fun value ->
                       require_no_archive
                         (Id.Workspace.to_string (State.workspace value.state));
                       worker (fun () -> Store.capture value.store ~state:value.state)
                       |> Disk.unwrap)
                   in
                   let captures =
                     List.map snapshots ~f:(fun snapshot ->
                       { Export_job.Capture.workspace = Snapshot.workspace snapshot
                       ; revision = Snapshot.revision snapshot
                       ; history_head = Snapshot.history_head snapshot
                       ; head = Snapshot.head snapshot
                       })
                   in
                   ( { Export_job.id = "export_" ^ Json.hash key
                     ; kind
                     ; destination
                     ; captures
                     ; omitted
                     ; status = Running
                     ; attempt = 1
                     ; cancel_requested = false
                     ; error = None
                     }
                   , snapshots ))
               in
               ensure_disjoint ~key (canonical_root job.destination);
               if
                 Map.existsi !active_exports ~f:(fun ~key:id ~data:_ ->
                   String.equal (find_export id).destination job.destination)
               then Json.fail Conflict "destination reserved by another active export";
               worker (fun () ->
                 Disk.protect (fun () ->
                   match Eio.Path.kind ~follow:false Eio.Path.(fs / job.destination) with
                   | `Not_found -> ()
                   | _ -> Json.fail Conflict "export destination already exists"))
               |> Disk.unwrap;
               let response = commit_job job in
               let control = Export_run.Control.create () in
               active_exports := Map.set !active_exports ~key:job.id ~data:control;
               Eio.Stream.add exports (Export (job, snapshots, control));
               response))
        | "upload.begin" ->
          Api_method.invoke Upload_api.begin_method ~params ~f:(fun request ->
            let identity = Upload_api.Begin_request.identity request in
            let value =
              get_loaded (Id.Workspace.to_string (Upload_api.Identity.workspace identity))
            in
            worker (fun () ->
              Store.begin_upload
                value.store
                ~now_unix_ms:observed_unix_ms
                ~id:(Upload_api.Identity.upload identity)
                ~actor:(Upload_api.Identity.actor identity)
                ~size_bytes:(Upload_api.Begin_request.size_bytes request)
                ~digest:(Upload_api.Begin_request.digest request))
            |> Result.map ~f:(Upload_api.Status.of_result identity ~method_))
          |> Disk.unwrap
        | "upload.chunk" ->
          Api_method.invoke Upload_api.chunk_method ~params ~f:(fun request ->
            let identity = Upload_api.Chunk_request.identity request in
            let value =
              get_loaded (Id.Workspace.to_string (Upload_api.Identity.workspace identity))
            in
            worker (fun () ->
              Store.upload_chunk
                value.store
                ~now_unix_ms:observed_unix_ms
                ~id:(Upload_api.Identity.upload identity)
                ~actor:(Upload_api.Identity.actor identity)
                ~offset:(Upload_api.Chunk_request.offset request)
                ~bytes:(Upload_api.Chunk_request.bytes request))
            |> Result.map ~f:(Upload_api.Status.of_result identity ~method_))
          |> Disk.unwrap
        | "upload.status" ->
          Api_method.invoke Upload_api.status_method ~params ~f:(fun identity ->
            let value =
              get_loaded (Id.Workspace.to_string (Upload_api.Identity.workspace identity))
            in
            worker (fun () ->
              Store.upload_status
                value.store
                ~id:(Upload_api.Identity.upload identity)
                ~actor:(Upload_api.Identity.actor identity))
            |> Result.map ~f:(Upload_api.Status.of_result identity ~method_))
          |> Disk.unwrap
        | "upload.list" ->
          Api_method.invoke Upload_api.list_method ~params ~f:(fun request ->
            let value =
              get_loaded
                (Id.Workspace.to_string (Upload_api.List_request.workspace request))
            in
            worker (fun () ->
              Store.list_uploads value.store ~now_unix_ms:observed_unix_ms)
            |> Result.map ~f:Upload_api.Listing.of_result)
          |> Disk.unwrap
        | "upload.abort" ->
          Api_method.invoke Upload_api.abort_method ~params ~f:(fun identity ->
            let value =
              get_loaded (Id.Workspace.to_string (Upload_api.Identity.workspace identity))
            in
            worker (fun () ->
              Store.abort_upload
                value.store
                ~id:(Upload_api.Identity.upload identity)
                ~actor:(Upload_api.Identity.actor identity))
            |> Result.map ~f:(fun () -> Upload_api.Aborted.confirmed))
          |> Disk.unwrap
        | "resource.read_chunk" ->
          Api_method.invoke Resource_read.chunk_method ~params ~f:(fun request ->
            let open Result.Let_syntax in
            let selector = Resource_read.Chunk_request.request request in
            let value =
              get_loaded
                (Id.Workspace.to_string (Resource_read.Request.workspace selector))
            in
            let%bind version =
              State.resource_version
                value.state
                (Resource_read.Request.resource selector)
                ~revision:(Resource_read.Request.version selector)
            in
            let%bind bytes, total_bytes =
              worker (fun () ->
                Store.read_blob_range
                  value.store
                  ~digest:version.digest
                  ~offset:(Resource_read.Chunk_request.byte_offset request)
                  ~length:(Resource_read.Chunk_request.max_bytes request))
            in
            Resource_read.Chunk.create request ~version ~bytes ~total_bytes)
          |> Disk.unwrap
        | "resource.read_text" ->
          Api_method.invoke Resource_read.text_range_method ~params ~f:(fun request ->
            let open Result.Let_syntax in
            let selector = Resource_read.Chunk_request.request request in
            let value =
              get_loaded
                (Id.Workspace.to_string (Resource_read.Request.workspace selector))
            in
            let%bind version =
              State.resource_version
                value.state
                (Resource_read.Request.resource selector)
                ~revision:(Resource_read.Request.version selector)
            in
            let%bind bytes, total_bytes =
              worker (fun () ->
                Store.read_blob_range
                  value.store
                  ~digest:version.digest
                  ~offset:(Resource_read.Chunk_request.byte_offset request)
                  ~length:(Resource_read.Chunk_request.max_bytes request))
            in
            Resource_read.Text_range.create request ~version ~bytes ~total_bytes)
          |> Disk.unwrap
        | "resource.read" ->
          Api_method.invoke Resource_read.text_method ~params ~f:(fun request ->
            let open Result.Let_syntax in
            let value =
              get_loaded
                (Id.Workspace.to_string (Resource_read.Request.workspace request))
            in
            let%bind version =
              State.resource_version
                value.state
                (Resource_read.Request.resource request)
                ~revision:(Resource_read.Request.version request)
            in
            let%bind text =
              worker (fun () -> Store.read_blob value.store ~digest:version.digest)
            in
            Resource_read.Text.create request ~version ~text)
          |> Disk.unwrap
        | "transaction.preflight" ->
          let value = get_loaded (Json.text (get "workspace_id")) in
          let query_params =
            match params with
            | `Object fields ->
              Json.obj (List.Assoc.remove fields "workspace_id" ~equal:String.equal)
            | _ -> Json.fail Invalid_argument "params must be an object"
          in
          let simulation =
            Api_codec.decode Preflight_api.Request.codec query_params |> Disk.unwrap
          in
          let timestamp =
            Time_ns.of_span_since_epoch
              (Time_ns.Span.of_sec (Eio.Time.now (Eio.Stdenv.clock env)))
            |> Time_ns.to_string_utc
          in
          let prepared =
            Transaction_preflight.run
              value.state
              simulation
              ~fresh:fresh_domain_id
              ~now_unix_ms:observed_unix_ms
              ~timestamp
            |> Disk.unwrap
          in
          Json.obj
            [ "workspace_revision", Json.int prepared.workspace_revision
            ; ( "data"
              , Api_codec.encode Preflight_api.Response.codec prepared |> Disk.unwrap )
            ]
        | "run.heartbeat" ->
          Api_method.invoke Heartbeat_api.observe ~params ~f:(fun request ->
            let open Result.Let_syntax in
            let value = get_loaded (Id.Workspace.to_string request.workspace_id) in
            let run = request.target_run_id in
            let actor = request.actor_id in
            let%bind () = State.validate_run_actor value.state ~run ~actor in
            let now_unix_ms =
              Int64.of_float (Eio.Time.now (Eio.Stdenv.clock env) *. 1000.)
            in
            worker (fun () -> Store.heartbeat value.store ~run ~actor ~now_unix_ms))
          |> Disk.unwrap
        | "run.heartbeat_get" ->
          Api_method.invoke Heartbeat_api.read ~params ~f:(fun request ->
            let value = get_loaded (Id.Workspace.to_string request.workspace_id) in
            worker (fun () -> Store.heartbeat_get value.store ~run:request.target_run_id))
          |> Disk.unwrap
        | method_
          when List.mem History_command.mutation_methods method_ ~equal:String.equal ->
          let workspace = Json.text (get "workspace_id") in
          let value = get_loaded workspace in
          let actor, run, key, request_hash, command =
            decode_history_command value ~method_ ~params ~observed_unix_ms
          in
          State.validate_targets value.state (History_command.session_scopes command)
          |> Disk.unwrap;
          List.iter (History_command.resource_versions command) ~f:(fun reference ->
            ignore
              (State.resource_version
                 value.state
                 reference.id
                 ~revision:(Some reference.revision)
               |> Disk.unwrap
               : Resource.Version.t));
          let execute
                ?available_buffered_bytes
                ?validate_buffered_owner
                ?on_before_publish
                journal
            =
            History_command.execute
              journal
              command
              ~now_unix_ms:observed_unix_ms
              ~actor
              ?run
              ?available_buffered_bytes
              ?validate_buffered_owner
              ?on_before_publish
              ~key
              ~request_hash
              ()
          in
          (match command with
           | Append { durability = Buffered; _ } ->
             let available_buffered_bytes = max_buffered_bytes - !buffered_bytes in
             let response, bytes =
               worker (fun () ->
                 Store.with_buffered_history value.store ~f:(fun journal ~validate ->
                   Result.map
                     (execute
                        ~available_buffered_bytes
                        ~validate_buffered_owner:validate
                        journal)
                     ~f:(fun response -> response, Session_store.buffered_bytes journal)))
               |> Disk.unwrap
             in
             update_buffered workspace bytes;
             response
           | Create _ | Archive _ | Append { durability = Durable; _ } ->
             flush_buffered workspace value |> Disk.unwrap;
             let response, published =
               during_history_publication workspace value (fun ~on_before_publish ->
                 Store.with_history value.store ~f:(fun journal ->
                   let before = Session_store.last_committed_head journal in
                   Result.map (execute ~on_before_publish journal) ~f:(fun response ->
                     ( response
                     , not
                         (Option.equal
                            String.equal
                            before
                            (Session_store.last_committed_head journal)) ))))
               |> Disk.unwrap
             in
             if published then Eio.Condition.broadcast value.history_changed;
             response)
        | method_
          when List.mem
                 ([ "attention.read"; "actor.overview"; "usage.aggregate"; "ticket.read" ]
                  @ Brief_api.query_methods
                  @ Communication.query_methods
                  @ Agent_run.query_methods
                  @ Ticket_amendment_api.query_methods
                  @ [ "project.readiness"
                    ; "ticket.hierarchy.get"
                    ; "reservation.contention"
                    ; "participant.list"
                    ; "activity.read"
                    ]
                  @ Evidence.query_methods
                  @ Ticket_recovery.query_methods
                  @ Resume_api.query_methods
                  @ Agent_run_policy.query_methods)
                 method_
                 ~equal:String.equal ->
          let value = get_loaded (Json.text (get "workspace_id")) in
          let query_params =
            match params with
            | `Object fields ->
              Json.obj
                (List.filter fields ~f:(fun (key, _) ->
                   not (String.equal key "workspace_id")))
            | _ -> Json.fail Invalid_argument "params must be an object"
          in
          State.query
            ~now_unix_ms:observed_unix_ms
            value.state
            ~method_
            ~params:query_params
          |> Disk.unwrap
        | "workspace.metrics" ->
          let value = get_loaded (Json.text (get "workspace_id")) in
          let fields =
            match params with
            | `Object fields ->
              List.filter fields ~f:(fun (key, _) ->
                not (String.equal key "workspace_id"))
            | _ -> Json.fail Invalid_argument "params must be an object"
          in
          let request =
            Api_codec.decode Workspace_metrics.Request.codec (Json.obj fields)
            |> Disk.unwrap
          in
          Option.iter request.at_revision ~f:(fun expected ->
            if not (Int.equal expected (State.revision value.state))
            then Json.fail Conflict "Planning capture changed");
          let planning = State.metrics value.state ~observed_unix_ms in
          let storage_admission, history_head, history_commits =
            worker (fun () ->
              let admission = Store.admission value.store |> Disk.unwrap in
              ( admission
              , Store.known_history_head value.store
              , Store.known_history_sequence value.store ))
          in
          let metrics =
            Workspace_metrics.create
              planning
              ~observed_unix_ms
              ~history_head
              ~history_commits
              ~storage_admission
            |> Disk.unwrap
          in
          Workspace_metrics.response metrics ~max_bytes:request.max_bytes |> Disk.unwrap
        | "coordinator.overview" ->
          let value = get_loaded (Json.text (get "workspace_id")) in
          let params =
            match params with
            | `Object fields ->
              Json.obj
                (List.filter fields ~f:(fun (key, _) ->
                   not (String.equal key "workspace_id")))
            | _ -> Json.fail Invalid_argument "params must be an object"
          in
          let selected =
            Disk.unwrap (Api_codec.decode Coordinator_api.Request.codec params)
          in
          let heartbeats =
            worker (fun () -> Store.heartbeat_observations value.store) |> Disk.unwrap
          in
          Coordinator.read
            ~workspace:(State.workspace value.state)
            ~revision:(State.revision value.state)
            ~head:(Store.head value.store)
            ~tickets:
              (State.coordination_tickets
                 ?run:(Coordinator_api.Request.run selected)
                 ~now_unix_ms:observed_unix_ms
                 value.state)
            ~runs:(State.agent_runs value.state)
            ~evidence:(State.evidence value.state)
            ~communication:(State.communication value.state)
            ~policies:(State.policies value.state)
            ~heartbeats
            ~now_unix_ms:observed_unix_ms
            ~params
          |> Disk.unwrap
        | "changes.read" ->
          let value = get_loaded (Json.text (get "workspace_id")) in
          let source =
            Option.value_map
              (Json.optional params "source")
              ~default:"planning"
              ~f:Json.text
          in
          if String.equal source "history"
          then (
            let capture =
              worker (fun () -> Store.history_capture value.store) |> Disk.unwrap
            in
            Change_feed.read
              ~workspace:(State.workspace value.state)
              ~revision:(Session_store.Capture.sequence capture)
              ~activity:(Session_store.Capture.activity capture)
              ~params
            |> Disk.unwrap)
          else
            State.query ~now_unix_ms:observed_unix_ms value.state ~method_ ~params
            |> Disk.unwrap
        | method_ when List.mem Facts.query_methods method_ ~equal:String.equal ->
          let value = get_loaded (Json.text (get "workspace_id")) in
          State.query ~now_unix_ms:observed_unix_ms value.state ~method_ ~params
          |> Disk.unwrap
        | _ ->
          let identity, command_params, key, request_hash =
            mutation_inputs ~method_ params
          in
          let id = Id.Workspace.to_string identity.workspace in
          let value = get_loaded id in
          let actor = identity.actor in
          let receipt = worker (fun () -> Store.receipt value.store ~key) in
          (match receipt with
           | Some receipt ->
             if not (String.equal receipt.request_hash request_hash)
             then
               Json.fail Idempotency_conflict "mutation ID reused with different content";
             receipt.response
           | None ->
             let command_params = resolve_ids ~method_ command_params in
             let command, upload =
               if String.equal method_ "resource.finish_upload"
               then (
                 let request =
                   Api_codec.decode Resource_api.Finish_request.codec command_params
                   |> Disk.unwrap
                 in
                 let upload = Resource_api.Finish_request.upload request in
                 let id =
                   match Resource_api.Finish_request.resource request with
                   | Some id -> id
                   | None -> failwith "resource.finish_upload ID was not resolved"
                 in
                 let expected_revision =
                   Resource_api.Finish_request.expected_revision request
                 in
                 let title = Resource_api.Finish_request.title request in
                 let filename = Resource_api.Finish_request.filename request in
                 let mime_type = Resource_api.Finish_request.mime_type request in
                 let digest, size_bytes =
                   worker (fun () -> Store.finish_upload value.store ~id:upload ~actor)
                   |> Disk.unwrap
                 in
                 ( Domain_command.Resource_publish
                     { id
                     ; expected_revision
                     ; title
                     ; filename
                     ; mime_type
                     ; digest
                     ; size_bytes
                     }
                 , Some upload ))
               else
                 ( Domain_command.decode ~method_ ~params:command_params |> Disk.unwrap
                 , None )
             in
             let release_failed_upload result =
               (match result with
                | Error problem
                  when not (Problem.equal_kind problem.Problem.kind Outcome_unknown) ->
                  Option.iter upload ~f:(fun id ->
                    worker (fun () -> Store.forget_upload value.store ~id))
                | Ok _ | Error _ -> ());
               result
             in
             let outcome =
               prepare value.state identity command
               |> release_failed_upload
               |> Disk.unwrap
             in
             (match outcome with
              | State.Submission.Observed observation ->
                Json.obj
                  [ ( "workspace_revision"
                    , Json.int (State.Observation.workspace_revision observation) )
                  ; "durable", `False
                  ; "result", State.Observation.result observation
                  ]
              | Prepared prepared ->
                let response =
                  during_planning_publication id (fun on_buffer_admission ->
                    Store.commit
                      ?on_buffer_admission
                      value.store
                      ~prepared
                      ~key
                      ~request_hash)
                  |> release_failed_upload
                  |> Disk.unwrap
                in
                publish_state id value (State.candidate prepared);
                Option.iter upload ~f:(fun id ->
                  worker (fun () -> Store.forget_upload value.store ~id));
                response)))
    in
    Eio.Fiber.fork_daemon ~sw (fun () ->
      (* A single dispatcher owns lookahead. The first ineligible message must be
         the next message dispatched, even if new work arrives during a sync. *)
      let lookahead = ref None in
      let peek () =
        if Option.is_none !lookahead
        then lookahead := Eio.Stream.take_nonblocking requests;
        !lookahead
      in
      let workspace_for_group request =
        if not (can_group_write (Json.text (Json.field request "method")))
        then None
        else
          Option.bind (Json.optional request "params") ~f:(fun params ->
            match Json.optional params "workspace_id" with
            | Some (`String workspace) -> Some workspace
            | _ -> None)
      in
      let waiting_member workspace =
        match peek () with
        | Some (Request (queued, request, resolver))
          when Option.exists (workspace_for_group request) ~f:(String.equal workspace) ->
          Some (queued, request, resolver)
        | _ -> None
      in
      let resolve_single request resolver =
        Eio.Promise.resolve resolver (dispatch request)
      in
      let group_if_waiting limits workspace request resolver =
        if Option.is_none (waiting_member workspace)
        then resolve_single request resolver
        else (
          let start =
            Json.decode (fun () ->
              let value = get_loaded workspace in
              let group =
                worker (fun () -> Store.begin_commit_group ~limits value.store)
                |> Disk.unwrap
              in
              value, group)
          in
          match start with
          | Error _ ->
            (* The ordinary path also recognizes already committed retry receipts
               on a fenced store. Preserve its error precedence. *)
            resolve_single request resolver
          | Ok (value, group) ->
            let flush group state replies =
              if not (List.is_empty replies)
              then (
                let result =
                  during_planning_publication workspace (fun on_buffer_admission ->
                    Store.commit_group ?on_buffer_admission value.store group)
                in
                Result.iter result ~f:(fun () -> publish_state workspace value state);
                List.iter (List.rev replies) ~f:(fun (resolver, response) ->
                  Eio.Promise.resolve resolver (Result.map result ~f:(fun () -> response))))
            in
            let stage group state request =
              Json.decode (fun () ->
                let method_, params = validate_request request in
                let identity, parameters, key, request_hash =
                  mutation_inputs ~method_ params
                in
                match Store.group_receipt group ~key with
                | Some _ -> None
                | None ->
                  let params = resolve_ids ~method_ parameters in
                  let command = Domain_command.decode ~method_ ~params |> Disk.unwrap in
                  (match prepare state identity command |> Disk.unwrap with
                   | State.Submission.Observed _ -> None
                   | Prepared prepared ->
                     (match
                        Store.add_to_commit_group group ~prepared ~key ~request_hash
                      with
                      | Ok (group, response) ->
                        Some (group, State.candidate prepared, response)
                      | Error (Transaction_rejected _ | Group_full) -> None)))
            in
            (* A duplicate, domain refusal, empty claim or oversized member is
                decided on its own after the preceding prefix is published. Thus
                a failed prefix can never leak a speculative response. *)
            let rec append group state replies request resolver =
              match stage group state request with
              | Error _ | Ok None ->
                flush group state replies;
                resolve_single request resolver
              | Ok (Some (group, state, response)) ->
                let replies = (resolver, response) :: replies in
                let next =
                  if Store.commit_group_at_capacity group
                  then None
                  else waiting_member workspace
                in
                (match next with
                 | None -> flush group state replies
                 | Some (queued, request, resolver) ->
                   lookahead := None;
                   Service_admission.dequeue ingress queued;
                   append group state replies request resolver)
            in
            append group value.state [] request resolver)
      in
      let rec loop () =
        serving_request := false;
        feed_slot_available := true;
        (* A reservation precedes any lifecycle request accepted after it.
           Consult the published state before taking the next FIFO message. *)
        if
          Option.is_some !reserved_feed
          && ((not (Int.equal !pending_scope_changes 0)) || feed_due ())
        then serve_reserved_feed ();
        (* Only the dispatcher publishes a persisted group. Retire it before
           selecting the next request so buffered admission regains its slots
           even when client traffic keeps the FIFO permanently full. *)
        (match !active_buffered_flush with
         | Some active when Eio.Promise.is_resolved active.persisted ->
           Eio.Cancel.protect (fun () ->
             finish_background_flush active |> log_history_flush)
         | Some _ | None -> ());
        let message =
          match !lookahead with
          | Some msg ->
            lookahead := None;
            msg
          | None -> Eio.Stream.take requests
        in
        serving_request := true;
        (match message with
         | Capture_search (queued, _, _) | Request (queued, _, _) ->
           Service_admission.dequeue ingress queued
         | Retention_tick
         | Retention_finished _
         | Capture_prefixes _
         | Flush_buffered_history _
         | Wake_buffered_history
         | Drain_buffered_history _
         | Queued_ticket_read _
         | Queued_history_append _
         | Export_finished _ -> ());
        (match message with
         | Capture_search (_, request, resolver) ->
           Eio.Promise.resolve resolver (Json.decode (fun () -> search_inputs request))
         | Capture_prefixes (workspace, captured, resources, resolver) ->
           let result =
             Json.decode (fun () ->
               let live = get_loaded workspace in
               if not (phys_equal captured live.indexer)
               then Json.fail Workspace_closed "workspace reopened during search";
               worker (fun () -> Store.capture_search_texts live.store ~resources)
               |> Disk.unwrap)
           in
           Eio.Promise.resolve resolver result
         | Retention_tick | Retention_finished _ ->
           Eio.Cancel.protect (fun () ->
             let operation =
               match message with
               | Retention_finished f -> f
               | _ ->
                 retention_tick_queued := false;
                 retention_tick
             in
             Result.iter_error (Json.decode operation) ~f:(fun p ->
               diagnostic (Json.canonical (Problem.to_json p) ^ "\n")))
         | Queued_ticket_read read -> read ()
         | Queued_history_append append -> Eio.Cancel.protect append
         | Flush_buffered_history resolver ->
           Eio.Cancel.protect (fun () ->
             match Doubly_linked.first buffered_workspaces with
             | None -> Eio.Promise.resolve resolver ()
             | Some workspace ->
               start_background_flush workspace (get_loaded workspace) resolver)
         | Wake_buffered_history -> ()
         | Drain_buffered_history resolver ->
           Eio.Cancel.protect (fun () ->
             drain_buffered () |> log_history_flush;
             Eio.Promise.resolve resolver ())
         | Request (_, request, resolver)
           when List.mem
                  (History_command.query_methods
                   @ [ "run.get"; "run.list"; "run.sessions" ])
                  (Json.text (Json.field request "method"))
                  ~equal:String.equal ->
           let queued =
             Service_admission.with_dispatch ingress ~f:(fun () ->
               Json.decode (fun () ->
                 if !registry_failed
                 then Json.fail Outcome_unknown "registry requires daemon restart";
                 let params = Json.field request "params" in
                 let method_ = Json.text (Json.field request "method") in
                 Option.iter
                   (Api_catalog.validate_request ~method_ ~params)
                   ~f:(fun result -> ignore (Disk.unwrap result : unit));
                 let workspace = Json.text (Json.field params "workspace_id") in
                 let value = get_loaded workspace in
                 let current =
                   worker (fun () -> Store.history_capture value.store) |> Disk.unwrap
                 in
                 enqueue_history value ~workspace ~current ~method_ ~params resolver))
           in
           (match queued with
            | Ok () -> ()
            | Error e -> Eio.Promise.resolve resolver (Error e))
         | Request (_, request, resolver) ->
           Eio.Cancel.protect (fun () ->
             let method_ = Json.text (Json.field request "method") in
             Service_admission.with_dispatch ingress ~f:(fun () ->
               match planning_group_limits with
               | None -> resolve_single request resolver
               | Some limits ->
                 (match workspace_for_group request with
                  | Some workspace -> group_if_waiting limits workspace request resolver
                  | None -> resolve_single request resolver));
             adjust_history_barrier request (-1);
             if changes_workspace_scope method_ then Int.decr pending_scope_changes)
         | Export_finished (id, result) ->
           Eio.Cancel.protect (fun () ->
             let job = find_export id in
             let canceled =
               Option.exists (Map.find !active_exports id) ~f:Export_run.Control.canceled
             in
             let status, error =
               match result with
               | Ok () -> Export_job.Completed, None
               | Error error ->
                 ( (if canceled
                    then Canceled
                    else if Problem.equal_kind error.kind Outcome_unknown
                    then Interrupted
                    else Failed)
                 , Some (Query_budget.prefix error.message ~max_bytes:4096) )
             in
             let job = { job with status; error } in
             (match
                Json.decode (fun () ->
                  save_registry
                    { !registry_state with
                      exports = Map.set !registry_state.exports ~key:id ~data:job
                    })
              with
              | Ok () -> ()
              | Error error -> diagnostic (Json.canonical (Problem.to_json error) ^ "\n"));
             active_exports := Map.remove !active_exports id;
             Eio.Condition.broadcast archive_changed;
             Eio.Condition.broadcast exports_changed));
        loop ()
      in
      loop ());
    Eio.Fiber.fork_daemon ~sw (fun () ->
      let rec loop () =
        Eio.Time.Mono.sleep (Eio.Stdenv.mono_clock env) 5.;
        if Atomic.get stopping
        then `Stop_daemon
        else (
          if
            (not !retention_tick_queued)
            && Option.is_none !active_archive
            && not (Map.is_empty !registry_state.retention)
          then (
            retention_tick_queued := true;
            Eio.Stream.add requests Retention_tick);
          loop ())
      in
      loop ());
    let listener = listen sw in
    if handle_signals
    then (
      let old_int =
        Signal.Expert.signal Signal.int (`Handle (fun _ -> Atomic.set stopping true))
      in
      let old_term =
        Signal.Expert.signal Signal.term (`Handle (fun _ -> Atomic.set stopping true))
      in
      Eio.Switch.on_release sw (fun () ->
        ignore (Signal.Expert.signal Signal.int old_int : Signal.Expert.behavior);
        ignore (Signal.Expert.signal Signal.term old_term : Signal.Expert.behavior)));
    on_ready ();
    let on_error exn = diagnostic (Exn.to_string exn ^ "\n") in
    let respond flow reserved_bytes =
      let submit request =
        let promise, resolver = Eio.Promise.create () in
        let queued = Service_admission.enqueue ingress ~now:(now ()) in
        let scope_change =
          changes_workspace_scope (Json.text (Json.field request "method"))
        in
        adjust_history_barrier request 1;
        if scope_change then Int.incr pending_scope_changes;
        (match Eio.Stream.add requests (Request (queued, request, resolver)) with
         | () -> ()
         | exception exn ->
           adjust_history_barrier request (-1);
           if scope_change then Int.decr pending_scope_changes;
           Service_admission.dequeue ingress queued;
           Exn.reraise exn "enqueue request");
        Eio.Promise.await promise
      in
      let submit_buffered_append workspace request =
        let window () =
          match !planning_window with
          | Some (owner, opened)
            when String.equal owner workspace && window_allowed workspace ->
            Option.join (Eio.Promise.peek opened)
          | Some _ | None -> None
        in
        (* A disk-dependent head blocks later appends in arrival order. Trying
           it once per window avoids decoding its payload on every arrival. *)
        let attempted = ref None in
        let try_window window request =
          if Option.exists !attempted ~f:(phys_equal window)
          then None
          else (
            attempted := Some window;
            Service_admission.with_dispatch ingress ~f:(fun () ->
              try_buffered_append workspace window request))
        in
        let immediate =
          if Hashtbl.mem waiting_appends workspace
          then None
          else Option.bind (window ()) ~f:(fun window -> try_window window request)
        in
        match immediate with
        | Some result -> result
        | None ->
          let promise, resolver = Eio.Promise.create () in
          let queued = Service_admission.enqueue ingress ~now:(now ()) in
          let queue =
            Hashtbl.find_or_add waiting_appends workspace ~default:Doubly_linked.create
          in
          let pending = ref (Some request) in
          let entry = ref None in
          let remove () =
            pending := None;
            Option.iter !entry ~f:(Doubly_linked.remove queue);
            entry := None;
            if Doubly_linked.is_empty queue then Hashtbl.remove waiting_appends workspace;
            Service_admission.dequeue ingress queued
          in
          let accepted = ref false in
          let try_queued window =
            match !pending with
            | Some request when !accepted ->
              (match try_window window request with
               | Some result ->
                 remove ();
                 Eio.Promise.resolve resolver result;
                 true
               | None -> false)
            | Some _ | None -> false
          in
          entry := Some (Doubly_linked.insert_last queue try_queued);
          let serve () =
            Option.iter !pending ~f:(fun request ->
              remove ();
              let result =
                Service_admission.with_dispatch ingress ~f:(fun () -> dispatch request)
              in
              Eio.Promise.resolve resolver result)
          in
          (match Eio.Stream.add requests (Queued_history_append serve) with
           | () ->
             accepted := true;
             if Option.is_some !pending
             then Option.iter (window ()) ~f:(promote_appends workspace)
           | exception exn ->
             remove ();
             Exn.reraise exn "enqueue buffered append");
          Eio.Promise.await promise
      in
      let submit_search request workspace =
        let queued = Service_admission.enqueue ingress ~now:(now ()) in
        let charged = ref true in
        let dequeue () =
          if !charged
          then (
            charged := false;
            Service_admission.dequeue ingress queued)
        in
        Exn.protect ~finally:dequeue ~f:(fun () ->
          (* Capture the workspace generation in FIFO order across lifecycle
             changes. A waiting search holds neither a revision nor a CPU slot. *)
          let target =
            if Int.equal !pending_scope_changes 0
            then Json.decode (fun () -> search_inputs request)
            else (
              let p, u = Eio.Promise.create () in
              Eio.Stream.add requests (Capture_search (queued, request, u));
              charged := false;
              Eio.Promise.await p)
          in
          Result.bind target ~f:(fun (indexer, through, params) ->
            Result.bind (Planning_indexer.await indexer ~through) ~f:(fun () ->
              Search_admission.with_slot search_slots ~workspace ~f:(fun () ->
                dequeue ();
                Json.decode (fun () ->
                  let state = Planning_indexer.capture indexer ~through |> Disk.unwrap in
                  let resources = State.search_resources state ~params |> Disk.unwrap in
                  let resource_texts =
                    match resources with
                    | [] -> Search.Text.Capture.of_texts []
                    | _ :: _ ->
                      let p, u = Eio.Promise.create () in
                      Eio.Stream.add
                        requests
                        (Capture_prefixes (workspace, indexer, resources, u));
                      Eio.Promise.await p |> Disk.unwrap
                  in
                  Service_admission.with_dispatch ingress ~f:(fun () ->
                    Eio.Executor_pool.submit_exn search_pool ~weight:1. (fun () ->
                      State.query_with_text_capture
                        state
                        ~method_:"search.query"
                        ~resource_texts
                        ~params))
                  |> Disk.unwrap)))))
      in
      let submit_history_search request params =
        let preceding =
          match
            ( !history_publication
            , Json.optional params "workspace_id"
            , Json.optional params "freshness" )
          with
          | ( Some (workspace, generation, ready)
            , Some (`String requested)
            , Some (`String ("published" | "indexed")) )
            when Int.equal !pending_scope_changes 0
                 && String.equal workspace requested
                 && Option.is_none (Json.optional params "head") ->
            Option.bind (Eio.Promise.peek ready) ~f:(fun capture ->
              Option.bind (Map.find !loaded workspace) ~f:(fun value ->
                if generation = !(value.history_generation)
                then Some (workspace, value, capture)
                else None))
          | _ -> None
        in
        match preceding with
        | None -> submit request
        | Some (workspace, value, current) ->
          let promise, resolver = Eio.Promise.create () in
          let queued =
            Service_admission.with_dispatch ingress ~f:(fun () ->
              Json.decode (fun () ->
                let method_, params = validate_request request in
                enqueue_history value ~workspace ~current ~method_ ~params resolver))
          in
          (match queued with
           | Ok () -> Eio.Promise.await promise
           | Error _ as error -> error)
      in
      let submit_ticket_read request =
        let promise, resolver = Eio.Promise.create () in
        let enqueued = now () in
        let queued = Service_admission.enqueue ingress ~now:enqueued in
        let entry = ref None in
        (* A promoted read leaves a marker in the FIFO. Drop its request and
           resolver before dispatch so the marker cannot retain either payload. *)
        let pending = ref (Some (request, resolver)) in
        let read () =
          match !pending with
          | None -> ()
          | Some (request, resolver) ->
            pending := None;
            Option.iter !entry ~f:(Doubly_linked.remove waiting_ticket_reads);
            entry := None;
            Service_admission.dequeue ingress queued;
            let result =
              Service_admission.with_dispatch ingress ~f:(fun () -> dispatch request)
            in
            Eio.Promise.resolve resolver result
        in
        (match Eio.Stream.add requests (Queued_ticket_read read) with
         | () ->
           if Option.is_some !pending
           then
             entry
             := Some (Doubly_linked.insert_last waiting_ticket_reads (enqueued, read))
         | exception exn ->
           Service_admission.dequeue ingress queued;
           Exn.reraise exn "enqueue ticket read");
        Eio.Promise.await promise
      in
      let submit_feed_read request =
        if (not !serving_request) || not (Int.equal !pending_scope_changes 0)
        then submit request
        else if
          !publishing_write
          && !feed_slot_available
          && Option.is_none !reserved_feed
          && feed_due ()
        then (
          consume_feed_slot ();
          Service_admission.with_dispatch ingress ~f:(fun () -> dispatch request))
        else if Option.is_some !reserved_feed
        then submit request
        else (
          let promise, resolve = Eio.Promise.create () in
          let queued = Service_admission.enqueue ingress ~now:(now ()) in
          reserved_feed
          := Some
               (fun () ->
                 Service_admission.dequeue ingress queued;
                 Eio.Promise.resolve
                   resolve
                   (Service_admission.with_dispatch ingress ~f:(fun () ->
                      dispatch request)));
          Exn.protect
            ~f:(fun () -> Eio.Promise.await promise)
            ~finally:(fun () ->
              if not (Eio.Promise.is_resolved promise)
              then (
                reserved_feed := None;
                Service_admission.dequeue ingress queued)))
      in
      let poll_query ?(planning_feed = false) query =
        Service_admission.poll ingress ~f:(fun () ->
          (if planning_feed then submit_feed_read query else submit query) |> Disk.unwrap)
      in
      let wait_on_workspace workspace ~condition ~poll =
        let original = get_loaded workspace in
        Eio.Condition.loop_no_mutex (condition original) (fun () ->
          let result = poll () in
          if not (phys_equal original.store (get_loaded workspace).store)
          then Json.fail Workspace_closed "workspace was reopened during this wait";
          result)
      in
      let wait_feed request =
        Json.decode (fun () ->
          let params = Json.field request "params" in
          let decoded =
            Disk.unwrap
              (Api_codec.decode
                 (Option.value_exn
                    (Change_feed_api.Request.codec ~method_:"changes.wait"))
                 params)
          in
          let timeout_ms = Change_feed_api.Request.timeout_ms decoded in
          let workspace =
            Id.Workspace.to_string (Change_feed_api.Request.workspace decoded)
          in
          let condition value =
            match Change_feed_api.Request.source decoded with
            | Planning -> value.planning_changed
            | History -> value.history_changed
          in
          let current = ref decoded in
          let latest = ref None in
          let poll () =
            let query =
              Json.obj
                [ "jsonrpc", Json.string "2.0"
                ; "workgraph_api", Current_format.value Application_api
                ; "id", Json.field request "id"
                ; "method", Json.string "changes.read"
                ; "params", Disk.unwrap (Change_feed_api.Request.read_params !current)
                ]
            in
            let result =
              poll_query
                ~planning_feed:
                  (Change_feed_api.Source.equal
                     (Change_feed_api.Request.source decoded)
                     Planning)
                query
            in
            latest := Some result;
            let needs_larger_budget =
              match Json.field result "needs_larger_budget" with
              | `True -> true
              | _ -> false
            in
            if Change_feed.has_items result || needs_larger_budget
            then Some result
            else (
              current
              := Change_feed_api.Request.with_cursor
                   !current
                   ~cursor:(Json.text (Json.field result "cursor"));
              None)
          in
          try
            Eio.Time.with_timeout_exn
              (Eio.Stdenv.clock env)
              (Float.of_int timeout_ms /. 1000.)
              (fun () -> wait_on_workspace workspace ~condition ~poll)
          with
          | Eio.Time.Timeout ->
            (match !latest with
             | Some response -> response
             | None ->
               Json.fail Storage_unavailable "feed read did not complete before timeout"))
      in
      let wait_inbox request =
        Json.decode (fun () ->
          let params = Json.field request "params" in
          Option.iter
            (Api_catalog.validate_request ~method_:"inbox.wait" ~params)
            ~f:(fun result -> ignore (Disk.unwrap result : unit));
          let timeout_ms =
            Option.value_map
              (Json.optional params "timeout_ms")
              ~default:20_000
              ~f:Json.integer
          in
          if timeout_ms < 1 || timeout_ms > 25_000
          then
            Json.fail
              Invalid_argument
              "inbox.wait timeout_ms: 25-second server cap (1..25000 milliseconds)";
          let fields =
            match params with
            | `Object fields ->
              List.filter fields ~f:(fun (key, _) -> not (String.equal key "timeout_ms"))
            | _ -> Json.fail Invalid_argument "params must be an object"
          in
          let query =
            Json.obj
              [ "jsonrpc", Json.string "2.0"
              ; "workgraph_api", Current_format.value Application_api
              ; "id", Json.field request "id"
              ; "method", Json.string "inbox.read"
              ; "params", Json.obj fields
              ]
          in
          let latest = ref None in
          let poll () =
            let result = poll_query query in
            latest := Some result;
            if
              (not (List.is_empty (Json.list (Json.field result "items"))))
              || Json.integer (Json.field result "remaining") > 0
            then Some result
            else None
          in
          (* A read never acknowledges delivery. Keep the caller's filters and
             lower bound unchanged across polls; a filtered empty page must not
             advance over unseen messages. An omitted upper bound is recaptured
             by each serialized read; an explicit bound remains fixed. *)
          try
            Eio.Time.with_timeout_exn
              (Eio.Stdenv.clock env)
              (Float.of_int timeout_ms /. 1000.)
              (fun () ->
                 wait_on_workspace
                   (Json.text (Json.field params "workspace_id"))
                   ~condition:(fun value -> value.planning_changed)
                   ~poll)
          with
          | Eio.Time.Timeout ->
            (match !latest with
             | Some response -> response
             | None ->
               Json.fail Storage_unavailable "inbox read did not complete before timeout"))
      in
      let wait_attention request =
        Json.decode (fun () ->
          let params = Json.field request "params" in
          Option.iter
            (Api_catalog.validate_request ~method_:"attention.wait" ~params)
            ~f:(fun result -> ignore (Disk.unwrap result : unit));
          let workspace = Json.field params "workspace_id" in
          let unscoped =
            match params with
            | `Object fields ->
              Json.obj
                (List.filter fields ~f:(fun (key, _) ->
                   not (String.equal key "workspace_id")))
            | _ -> assert false
          in
          let selected =
            Api_codec.decode
              (Option.value_exn (Attention_api.Request.codec ~method_:"attention.wait"))
              unscoped
            |> Disk.unwrap
          in
          let current = ref selected in
          let latest = ref None in
          let poll () =
            let read_params = Attention_api.Request.read_params !current in
            let fields =
              match read_params with
              | `Object fields -> fields
              | _ -> assert false
            in
            let query =
              Json.obj
                [ "jsonrpc", Json.string "2.0"
                ; "workgraph_api", Current_format.value Application_api
                ; "id", Json.field request "id"
                ; "method", Json.string "attention.read"
                ; "params", Json.obj (("workspace_id", workspace) :: fields)
                ]
            in
            let result = poll_query query in
            latest := Some result;
            if Attention.has_attention result
            then Some result
            else (
              current
              := Attention_api.Request.with_cursor
                   !current
                   (Json.field (Json.field result "data") "cursor" |> Json.text);
              None)
          in
          (* loop_no_mutex registers before poll's yielding serialized submit;
             a commit during read/park therefore cannot be lost. *)
          try
            Eio.Time.with_timeout_exn
              (Eio.Stdenv.clock env)
              (Float.of_int (Attention_api.Request.timeout_ms selected) /. 1000.)
              (fun () ->
                 wait_on_workspace
                   (Json.text (Json.field params "workspace_id"))
                   ~condition:(fun value -> value.planning_changed)
                   ~poll)
          with
          | Eio.Time.Timeout ->
            (match !latest with
             | Some result -> result
             | None ->
               Json.fail
                 Storage_unavailable
                 "attention read did not complete before timeout"))
      in
      let write_response response =
        try
          Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 30. (fun () ->
            Framing.write flow response)
        with
        | Eio.Time.Timeout | End_of_file -> ()
      in
      let rejection_id = ref `Null in
      let envelope =
        try
          let request =
            Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 30. (fun () ->
              Framing.read_with_reservation flow ~reserve:(fun ~bytes ->
                Service_admission.reserve_frame ingress ~bytes;
                reserved_bytes := bytes))
          in
          rejection_id := Option.value (Protocol.server_request_id request) ~default:`Null;
          match Json.optional request "id" with
          | None -> None
          | Some _ ->
            Protocol.validate_server_request request |> Disk.unwrap;
            Some (request, !rejection_id)
        with
        | Json.Decode_error error ->
          write_response
            (Protocol.error_response_json ~id:!rejection_id ~code:Invalid_envelope error);
          None
        | End_of_file | Eio.Time.Timeout -> None
      in
      try
        match envelope with
        | None -> ()
        | Some (request, id) ->
          let method_ = Json.text (Json.field request "method") in
          let result =
            match Api_catalog.find method_ with
            | None ->
              Error (Problem.create Invalid_argument ("unknown method: " ^ method_))
            | Some _ ->
              let params =
                Option.value (Json.optional request "params") ~default:(Json.obj [])
              in
              let string_field key =
                match Json.optional params key with
                | Some (`String id) -> Some id
                | _ -> None
              in
              let observer =
                List.mem
                  [ "changes.wait"; "inbox.wait"; "attention.wait" ]
                  method_
                  ~equal:String.equal
              in
              Service_admission.with_request
                ingress
                ~observer
                ~bytes:!reserved_bytes
                ~workspace:(string_field "workspace_id")
                ~actor:(string_field "actor_id")
                ~f:(fun () ->
                  if observer
                  then
                    Eio.Fiber.first
                      (fun () ->
                         if String.equal method_ "changes.wait"
                         then wait_feed request
                         else if String.equal method_ "attention.wait"
                         then wait_attention request
                         else wait_inbox request)
                      (fun () ->
                         ignore (Eio.Flow.single_read flow (Cstruct.create 1) : int);
                         Error
                           (Problem.create Invalid_argument "one request per connection"))
                  else if String.equal method_ "session.append"
                  then (
                    match history_durability, string_field "workspace_id" with
                    | Buffered, Some workspace -> submit_buffered_append workspace request
                    | Durable, _ | Buffered, None -> submit request)
                  else if String.equal method_ "search.query"
                  then
                    submit_search
                      request
                      (Option.value (string_field "workspace_id") ~default:"")
                  else if String.equal method_ "history.search"
                  then submit_history_search request params
                  else if String.equal method_ (Api_method.name Daemon_methods.load)
                  then
                    Json.decode (fun () ->
                      Api_method.invoke Daemon_methods.load ~params ~f:(fun () ->
                        Ok (Service_admission.snapshot ingress ~now:(now ())))
                      |> Disk.unwrap)
                  else if
                    !publishing_write
                    && Int.equal !pending_scope_changes 0
                    && reads_published_state method_
                  then
                    Service_admission.with_dispatch ingress ~f:(fun () ->
                      dispatch request)
                  else if
                    String.equal method_ "changes.read"
                    &&
                    match params with
                    | `Object _ ->
                      (match Json.optional params "source" with
                       | None | Some (`String "planning") -> true
                       | _ -> false)
                    | _ -> false
                  then submit_feed_read request
                  else if
                    promote_waiting_reads
                    && (String.equal method_ "ticket.context"
                        || String.equal method_ "ticket.list")
                  then submit_ticket_read request
                  else submit request)
          in
          (* Starting cancellation in the dispatcher can race this connection's
             reply. Stop after its bounded write attempt, even if the peer has
             disconnected; other admitted work still drains through the barrier. *)
          Exn.protect
            ~finally:(fun () ->
              if
                Result.is_ok result
                && String.equal
                     (Json.text (Json.field request "method"))
                     "daemon.shutdown"
              then Atomic.set stopping true)
            ~f:(fun () ->
              let response =
                match result with
                | Ok result ->
                  let method_ = Json.text (Json.field request "method") in
                  let result =
                    Api_response.project (Service_response.layout method_) result
                  in
                  ignore (Api_catalog.validate_response ~method_ result : unit option);
                  let result = Api_response.to_json result in
                  Json.obj [ "jsonrpc", Json.string "2.0"; "id", id; "result", result ]
                | Error error ->
                  Protocol.error_response_json ~id ~code:Application_failure error
              in
              write_response response)
      with
      | End_of_file | Eio.Time.Timeout -> ()
    in
    Eio.Fiber.first
      (fun () ->
         Eio.Net.run_server
           ~max_connections:Service_admission.connection_limit
           ~on_error
           listener
           (fun flow _ ->
              Service_admission.with_connection ingress ~f:(fun () ->
                let reserved_bytes = ref 0 in
                Exn.protect
                  ~finally:(fun () ->
                    Service_admission.release_frame ingress ~bytes:!reserved_bytes)
                  ~f:(fun () -> respond flow reserved_bytes))))
      (fun () ->
         let rec poll () =
           if not (Atomic.get stopping)
           then (
             Eio.Time.sleep (Eio.Stdenv.clock env) 0.05;
             poll ())
         in
         poll ());
    (* Queue a barrier behind already admitted operations before closing files. *)
    let promise, resolver = Eio.Promise.create () in
    Eio.Stream.add requests (Drain_buffered_history resolver);
    Eio.Promise.await promise;
    Atomic.set stop_history_catchups true;
    Map.iter !active_exports ~f:(fun control ->
      ignore (Export_run.Control.cancel control : bool));
    while Option.is_some !active_archive do
      Eio.Condition.await_no_mutex archive_changed
    done;
    while not (Map.is_empty !active_exports) do
      Eio.Condition.await_no_mutex exports_changed
    done;
    Eio.Stream.add exports Stop_exports;
    while not (Map.is_empty !history_pins) do
      Eio.Condition.await_no_mutex history_changed
    done;
    Eio.Stream.add history_fast_jobs Stop_history;
    Eio.Stream.add history_slow_jobs Stop_history;
    Map.iter !loaded ~f:(fun value -> Planning_indexer.close value.indexer);
    let stores = List.map (Map.data !loaded) ~f:(fun value -> value.store) in
    worker (fun () ->
      List.iter stores ~f:(fun store ->
        (match Store.flush_heartbeats store with
         | Ok () -> ()
         | Error error -> diagnostic (Json.canonical (Problem.to_json error) ^ "\n"));
        Store.close store);
      Eio.Resource.close registry_lock);
    Eio.Stream.add jobs Stop)
;;

let serve_with_history_policy ~history_durability ~env ~registry ~listener =
  serve_with
    ~history_durability
    ~env
    ~registry
    ~promote_waiting_reads:false
    ~planning_group_limits:(Some Planning_group_limits.default)
    ~search_workers:1
    ~handle_signals:false
    ~listen:(fun _ -> listener)
    ~on_ready:ignore
;;

let serve = serve_with_history_policy ~history_durability:Buffered

let run_with_history_policy
      ~history_durability
      ~search_workers
      ~planning_group_limits
      ~promote_waiting_reads
      ~env
      ~registry
      ~socket
  =
  if search_workers < 1 || search_workers > 2
  then Json.fail Invalid_argument "search workers must be 1 or 2";
  Platform.validate_socket_path socket |> Disk.unwrap;
  Disk.absolute registry;
  let diagnostic event =
    Platform.write_diagnostic
      (Eio.Stdenv.stderr env)
      (sprintf "workgraph daemon %s registry=%S socket=%S\n" event registry socket)
  in
  diagnostic "starting";
  match
    Eio.Switch.run (fun owner_sw ->
      let owner =
        Platform.Socket_owner.acquire
          ~sw:owner_sw
          ~fs:(Eio.Stdenv.fs env :> Eio.Fs.dir_ty Eio.Path.t)
          ~path:socket
      in
      serve_with
        ~history_durability
        ~env
        ~registry
        ~promote_waiting_reads
        ~planning_group_limits
        ~search_workers
        ~handle_signals:true
        ~on_ready:(fun () -> diagnostic "ready")
        ~listen:(fun sw ->
          Platform.Socket_owner.listen
            owner
            ~sw
            ~backlog:Service_admission.connection_limit
            ~on_cleanup_error:(fun message ->
              diagnostic ("socket cleanup failed: " ^ message))))
  with
  | () -> diagnostic "shutdown complete"
  | exception ((Json.Decode_error _ | Eio.Io _ | Core_unix.Unix_error _) as exn) ->
    let backtrace = Stdlib.Printexc.get_raw_backtrace () in
    diagnostic ("failed: " ^ Exn.to_string exn);
    Stdlib.Printexc.raise_with_backtrace exn backtrace
;;

let run_with_search_workers = run_with_history_policy ~history_durability:Buffered
let run_with_planning_groups = run_with_search_workers ~search_workers:1

let run_with_scheduling ~group_planning_writes =
  run_with_planning_groups
    ~planning_group_limits:
      (Option.some_if group_planning_writes Planning_group_limits.default)
;;

let run_with_read_scheduling =
  run_with_planning_groups ~planning_group_limits:(Some Planning_group_limits.default)
;;

let run = run_with_read_scheduling ~promote_waiting_reads:false
