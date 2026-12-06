open Core

type job =
  | Job : (unit -> 'a) * 'a Eio.Promise.u -> job
  | Stop

type loaded =
  { store : Store.t
  ; state : State.t
  ; planning_changed : Eio.Condition.t
  ; history_changed : Eio.Condition.t
  ; planning_admission : Admission.t list
  }

let loaded_capture ~store ~state =
  { store
  ; state
  ; planning_admission = State.admission state
  ; planning_changed = Eio.Condition.create ()
  ; history_changed = Eio.Condition.create ()
  }
;;

type history_lane =
  | Fast
  | Slow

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
  | "run.register"
  | "ticket.claim_next"
  | "ticket.start"
  | "ticket.progress"
  | "ticket.finish" -> true
  | _ -> false
;;

(* Only the captured planning state and owned resource text cross to the search
   domain. No worker may look up the live registry or touch the Store. *)
type search_capture =
  { state : State.t
  ; resource_texts : Search.Text.t list
  ; params : Jsonaf.t
  }

type message =
  | Capture_search of
      Service_admission.queued
      * Jsonaf.t
      * (search_capture, Problem.t) Result.t Eio.Promise.u
  | Request of
      Service_admission.queued option
      * Jsonaf.t
      * (Jsonaf.t, Problem.t) Result.t Eio.Promise.u
  | Queued_ticket_read of (unit -> unit)
  | Export_finished of string * (unit, Problem.t) Result.t
  | History_finished of
      { workspace : string
      ; root : string
      ; generation : int
      ; lane : history_lane
      ; capture : (Session_store.Capture.t * int) option
      ; result : (Jsonaf.t, Problem.t) Result.t
      ; resolver : (Jsonaf.t, Problem.t) Result.t Eio.Promise.u
      }

type history_work =
  | History_query of
      { workspace : string
      ; root : string
      ; generation : int
      ; capture : Session_store.Capture.t
      ; planning_capture : (Agent_run.t * int) option
      ; method_ : string
      ; params : Jsonaf.t
      ; resolver : (Jsonaf.t, Problem.t) Result.t Eio.Promise.u
      }
  | Stop_history

type export_work =
  | Export of Export_job.t * Snapshot.t list * Export_run.Control.t
  | Stop_exports

let serve_with
      ~env
      ~registry
      ~listen
      ~handle_signals
      ~on_ready
      ~promote_waiting_reads
      ~group_planning_writes
  =
  let fs = (Eio.Stdenv.fs env :> Eio.Fs.dir_ty Eio.Path.t) in
  let diagnostic text = Platform.write_diagnostic (Eio.Stdenv.stderr env) text in
  Disk.absolute registry;
  Eio.Switch.run (fun sw ->
    let search_pool =
      Eio.Executor_pool.create ~sw ~domain_count:1 (Eio.Stdenv.domain_mgr env)
    in
    let search_slot = Eio.Semaphore.make 1 in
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
    let open_root root =
      worker (fun () -> Store.open_existing ~sw:worker_sw ~fs ~root) |> Disk.unwrap
    in
    let check_known store (registration : Registry.Registration.t) =
      Option.iter registration.known_head ~f:(fun digest ->
        if not (worker (fun () -> Store.has_ancestor store ~digest))
        then Json.fail Conflict "workspace head diverged from last closed head");
      Option.iter registration.known_history_head ~f:(fun digest ->
        ignore
          (worker (fun () ->
             Store.with_history store ~f:(fun journal ->
               Session_store.capture_at journal ~head:(Some digest)))
           |> Disk.unwrap
           : Session_store.Capture.t))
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
            let store, state = open_root r.root in
            match
              Json.decode (fun () ->
                if not (String.equal id (Id.Workspace.to_string (State.workspace state)))
                then Json.fail Conflict "registered identity changed";
                check_known store r)
            with
            | Ok () -> loaded_capture ~store ~state
            | Error error ->
              worker (fun () -> Store.close store);
              raise (Json.Decode_error error))
        in
        match result with
        | Ok value -> loaded := Map.set !loaded ~key:id ~data:value
        | Error error -> failures := Map.set !failures ~key:id ~data:error));
    let requests = Eio.Stream.create 128 in
    let ingress = Service_admission.create () in
    let now () = Eio.Time.Mono.now (Eio.Stdenv.mono_clock env) in
    let history_lane_limit = 16 in
    let history_fast_jobs = Eio.Stream.create history_lane_limit in
    let history_slow_jobs = Eio.Stream.create history_lane_limit in
    let history_fast_count = ref 0 in
    let history_slow_count = ref 0 in
    let history_pins = ref String.Map.empty in
    let history_changed = Eio.Condition.create () in
    let history_cache = History_capture_cache.create () in
    let requested_head capture params =
      match Json.optional params "head" with
      | None -> Session_store.Capture.head capture
      | Some `Null -> None
      | Some value -> Some (Json.text value)
    in
    let start_history_worker lane queue =
      Eio.Fiber.fork ~sw (fun () ->
        Eio.Domain_manager.run (Eio.Stdenv.domain_mgr env) (fun () ->
          let indexes = ref [] in
          let captures = History_capture_cache.create () in
          let rec loop () =
            match Eio.Stream.take queue with
            | Stop_history -> ()
            | History_query
                { workspace
                ; root
                ; generation
                ; capture
                ; planning_capture
                ; method_
                ; params
                ; resolver
                } ->
              let resolved = ref None in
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
                        Session_store.resolve_capture capture ~fs ~root ~head
                        |> Disk.unwrap)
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
                    | None -> History_index.create ~fs ~root
                  in
                  indexes
                  := (root, generation, index)
                     :: List.take
                          (List.filter !indexes ~f:(fun (cached_root, _, _) ->
                             not (String.equal root cached_root)))
                          7;
                  if String.equal method_ "history.search"
                  then History_index.rebuild index capture |> Disk.unwrap;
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
                      Run_sessions.read view ~run ~workspace_revision ~params
                      |> Disk.unwrap)
                    else Run_sessions.query view ~runs ~method_ ~params |> Disk.unwrap)
              in
              Eio.Stream.add
                requests
                (History_finished
                   { workspace
                   ; root
                   ; generation
                   ; lane
                   ; capture = !resolved
                   ; result
                   ; resolver
                   });
              loop ()
          in
          loop ()))
    in
    start_history_worker Fast history_fast_jobs;
    start_history_worker Slow history_slow_jobs;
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
    let ensure_unpinned id =
      if Map.mem !history_pins id
      then Json.fail Conflict "workspace pinned by active history query";
      if
        Map.existsi !active_exports ~f:(fun ~key:job_id ~data:_ ->
          Export_job.contains (find_export job_id) ~workspace:id)
      then Json.fail Conflict "workspace pinned by active export; wait or cancel the job"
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
    let ensure_disjoint ~key root =
      let check other =
        if overlaps root (canonical_root other)
        then Json.fail Conflict "directory overlaps registered or reserved storage"
      in
      check registry;
      Map.iter !registry_state.registrations ~f:(fun r -> check r.root);
      Map.iteri !registry_state.creates ~f:(fun ~key:other ~data:r ->
        if not (String.equal key other) then check r.root);
      Map.iteri !registry_state.restores ~f:(fun ~key:other ~data:plan ->
        if not (String.equal key other)
        then List.iter plan.targets ~f:(fun target -> check target.root));
      Map.iteri !active_exports ~f:(fun ~key:id ~data:_ ->
        check (find_export id).destination)
    in
    let stopping = Atomic.make false in
    let get_loaded id =
      match Map.find !loaded id with
      | Some value -> value
      | None -> Json.fail Workspace_closed "workspace is closed or unavailable"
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
    let publishing_planning_write = ref false in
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
        state
        ?run:identity.run
        ~now_unix_ms:(Int64.of_float (time *. 1000.))
        command
        ~actor:identity.actor
        ~timestamp
    in
    let publish_state id value state =
      loaded
      := Map.set
           !loaded
           ~key:id
           ~data:{ value with state; planning_admission = State.admission state };
      Eio.Condition.broadcast value.planning_changed
    in
    let during_publication f =
      publishing_planning_write := true;
      Exn.protect
        ~finally:(fun () -> publishing_planning_write := false)
        ~f:(fun () -> await_publication (start_worker_job f))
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
          Api_method.invoke Daemon_methods.shutdown ~params ~f:(fun () -> Ok true)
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
                let store, state = open_root root in
                let id = Id.Workspace.to_string (State.workspace state) in
                let result =
                  Json.decode (fun () ->
                    if
                      Map.existsi !registry_state.creates ~f:(fun ~key:other ~data:r ->
                        (not (String.equal other key))
                        && Id.Workspace.equal r.workspace (State.workspace state))
                    then Json.fail Conflict "workspace ID reserved by pending creation";
                    if
                      Map.exists !registry_state.restores ~f:(fun plan ->
                        List.exists plan.targets ~f:(fun target ->
                          Id.Workspace.equal
                            target.capture.workspace
                            (State.workspace state)))
                    then Json.fail Conflict "workspace ID reserved by pending restore";
                    let known_head =
                      match Map.find !registry_state.registrations id with
                      | None -> None
                      | Some previous ->
                        if previous.is_open || Map.mem !loaded id
                        then
                          Json.fail
                            Conflict
                            "workspace ID already registered; close before moving";
                        worker (fun () ->
                          Disk.protect (fun () ->
                            match
                              Eio.Path.kind ~follow:false Eio.Path.(fs / previous.root)
                            with
                            | `Not_found -> ()
                            | _ ->
                              Json.fail
                                Conflict
                                "previous root still exists; unregister it before \
                                 selecting a copy"))
                        |> Disk.unwrap;
                        check_known store previous;
                        previous.known_head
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
                let store, state = open_root r.root in
                let result =
                  Json.decode (fun () ->
                    if
                      not
                        (String.equal id (Id.Workspace.to_string (State.workspace state)))
                    then Json.fail Conflict "workspace identity changed";
                    check_known store r;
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
                       let value =
                         get_loaded (Id.Workspace.to_string captured.workspace)
                       in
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
          let value = get_loaded (Json.text (get "workspace_id")) in
          let actor = Id.Actor.t_of_jsonaf (get "actor_id") in
          let run = Option.map (Json.optional params "run_id") ~f:Id.Run.t_of_jsonaf in
          let key, request_hash = Registry.request ~method_ ~params |> Disk.unwrap in
          let command_params =
            match params with
            | `Object fields ->
              Json.obj
                (List.filter fields ~f:(fun (key, _) ->
                   not
                     (List.mem
                        [ "workspace_id"; "actor_id"; "run_id"; "mutation_id" ]
                        key
                        ~equal:String.equal)))
            | _ -> Json.fail Invalid_argument "params must be an object"
          in
          let command =
            History_command.decode
              ~now_unix_ms:observed_unix_ms
              ~workspace:(State.workspace value.state)
              ~actor
              ?run
              ~method_
              ~params:command_params
              ()
            |> Disk.unwrap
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
          let response, published =
            worker (fun () ->
              Store.with_history value.store ~f:(fun journal ->
                let before = Session_store.last_committed_head journal in
                Result.map
                  (History_command.execute
                     journal
                     command
                     ~now_unix_ms:observed_unix_ms
                     ~actor
                     ?run
                     ~key
                     ~request_hash
                     ())
                  ~f:(fun response ->
                    ( response
                    , not
                        (Option.equal
                           String.equal
                           before
                           (Session_store.last_committed_head journal)) ))))
            |> Disk.unwrap
          in
          if published then Eio.Condition.broadcast value.history_changed;
          response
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
          let storage_admission, history_head =
            worker (fun () ->
              let admission = Store.admission value.store |> Disk.unwrap in
              admission, Store.known_history_head value.store)
          in
          let metrics =
            Workspace_metrics.create
              planning
              ~observed_unix_ms
              ~history_head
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
                  during_publication (fun () ->
                    Store.commit value.store ~prepared ~key ~request_hash)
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
        | Some (Request (Some queued, request, resolver))
          when Option.exists (workspace_for_group request) ~f:(String.equal workspace) ->
          Some (queued, request, resolver)
        | _ -> None
      in
      let resolve_single request resolver =
        Eio.Promise.resolve resolver (dispatch request)
      in
      let group_if_waiting workspace request resolver =
        if Option.is_none (waiting_member workspace)
        then resolve_single request resolver
        else (
          let start =
            Json.decode (fun () ->
              let value = get_loaded workspace in
              let group =
                worker (fun () -> Store.begin_commit_group value.store) |> Disk.unwrap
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
                  during_publication (fun () -> Store.commit_group value.store group)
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
        let message =
          match !lookahead with
          | Some msg ->
            lookahead := None;
            msg
          | None -> Eio.Stream.take requests
        in
        serving_request := true;
        (match message with
         | Capture_search (queued, _, _) | Request (Some queued, _, _) ->
           Service_admission.dequeue ingress queued
         | Request (None, _, _)
         | Queued_ticket_read _ | History_finished _ | Export_finished _ -> ());
        (match message with
         | Capture_search (_, request, resolver) ->
           let capture =
             Service_admission.with_dispatch ingress ~f:(fun () ->
               Json.decode (fun () ->
                 let _, params = validate_request request in
                 let value = get_loaded (Json.text (Json.field params "workspace_id")) in
                 let resources =
                   State.search_resources value.state ~params |> Disk.unwrap
                 in
                 let resource_texts =
                   match resources with
                   | [] -> []
                   | _ :: _ ->
                     worker (fun () -> Store.extract_search_texts value.store ~resources)
                     |> Disk.unwrap
                 in
                 { state = value.state; resource_texts; params }))
           in
           Eio.Promise.resolve resolver capture
         | Queued_ticket_read read -> read ()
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
                 let root = Store.root value.store in
                 let generation = Store.cache_generation value.store in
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
                 let queue, count =
                   if
                     String.equal method_ "history.search"
                     || (Option.is_some head
                         && not
                              (Option.equal
                                 String.equal
                                 (Session_store.Capture.head capture)
                                 head))
                   then history_slow_jobs, history_slow_count
                   else history_fast_jobs, history_fast_count
                 in
                 if !count >= history_lane_limit
                 then
                   Json.fail
                     Conflict
                     "history read lane is full; retry with bounded backoff; writes use \
                      separate admission";
                 let params =
                   match params with
                   | `Object fields ->
                     Json.obj
                       (List.filter fields ~f:(fun (key, _) ->
                          not (String.equal key "workspace_id")))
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
                      ; root = Store.root value.store
                      ; generation = Store.cache_generation value.store
                      ; capture
                      ; planning_capture =
                          (if
                             List.mem
                               [ "run.get"; "run.list"; "run.sessions" ]
                               method_
                               ~equal:String.equal
                           then
                             Some
                               (State.agent_runs value.state, State.revision value.state)
                           else None)
                      ; method_ = Json.text (Json.field request "method")
                      ; params
                      ; resolver
                      })))
           in
           (match queued with
            | Ok () -> ()
            | Error e -> Eio.Promise.resolve resolver (Error e))
         | History_finished
             { workspace; root; generation; lane; capture; result; resolver } ->
           (match lane with
            | Fast -> decr history_fast_count
            | Slow -> decr history_slow_count);
           Option.iter capture ~f:(fun (capture, weight) ->
             History_capture_cache.add history_cache ~root ~generation ~capture ~weight);
           (match Map.find !history_pins workspace with
            | Some n when n > 1 ->
              history_pins := Map.set !history_pins ~key:workspace ~data:(n - 1)
            | Some _ | None -> history_pins := Map.remove !history_pins workspace);
           Eio.Condition.broadcast history_changed;
           Eio.Promise.resolve resolver result
         | Request (_, request, resolver) ->
           Eio.Cancel.protect (fun () ->
             let method_ = Json.text (Json.field request "method") in
             Service_admission.with_dispatch ingress ~f:(fun () ->
               match
                 if group_planning_writes then workspace_for_group request else None
               with
               | Some workspace -> group_if_waiting workspace request resolver
               | None -> resolve_single request resolver);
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
             Eio.Condition.broadcast exports_changed));
        loop ()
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
        if scope_change then Int.incr pending_scope_changes;
        (match Eio.Stream.add requests (Request (Some queued, request, resolver)) with
         | () -> ()
         | exception exn ->
           if scope_change then Int.decr pending_scope_changes;
           Service_admission.dequeue ingress queued;
           Exn.reraise exn "enqueue request");
        Eio.Promise.await promise
      in
      let submit_search request =
        (* Wait before capturing a revision so a burst cannot pin many old
           snapshots. Writes and unrelated reads continue in the dispatcher. *)
        let queued = Service_admission.enqueue ingress ~now:(now ()) in
        (match Eio.Semaphore.acquire search_slot with
         | () -> ()
         | exception exn ->
           Service_admission.dequeue ingress queued;
           Exn.reraise exn "wait for planning search");
        Exn.protect
          ~finally:(fun () -> Eio.Semaphore.release search_slot)
          ~f:(fun () ->
            let p, u = Eio.Promise.create () in
            (match Eio.Stream.add requests (Capture_search (queued, request, u)) with
             | () -> ()
             | exception exn ->
               Service_admission.dequeue ingress queued;
               Exn.reraise exn "enqueue planning search");
            Result.bind (Eio.Promise.await p) ~f:(fun { state; resource_texts; params } ->
              Service_admission.with_dispatch ingress ~f:(fun () ->
                Eio.Executor_pool.submit_exn search_pool ~weight:1. (fun () ->
                  State.query_with_texts
                    state
                    ~method_:"search.query"
                    ~resource_texts
                    ~params))))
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
          !publishing_planning_write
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
                  else if String.equal method_ "search.query"
                  then submit_search request
                  else if String.equal method_ (Api_method.name Daemon_methods.load)
                  then
                    Json.decode (fun () ->
                      Api_method.invoke Daemon_methods.load ~params ~f:(fun () ->
                        Ok (Service_admission.snapshot ingress ~now:(now ())))
                      |> Disk.unwrap)
                  else if
                    !publishing_planning_write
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
    Eio.Stream.add
      requests
      (Request
         ( None
         , Json.obj
             [ "jsonrpc", Json.string "2.0"
             ; "workgraph_api", Current_format.value Application_api
             ; "id", Json.string "shutdown"
             ; "method", Json.string "daemon.health"
             ]
         , resolver ));
    ignore (Eio.Promise.await promise : (Jsonaf.t, Problem.t) Result.t);
    Map.iter !active_exports ~f:(fun control ->
      ignore (Export_run.Control.cancel control : bool));
    while not (Map.is_empty !active_exports) do
      Eio.Condition.await_no_mutex exports_changed
    done;
    Eio.Stream.add exports Stop_exports;
    while not (Map.is_empty !history_pins) do
      Eio.Condition.await_no_mutex history_changed
    done;
    Eio.Stream.add history_fast_jobs Stop_history;
    Eio.Stream.add history_slow_jobs Stop_history;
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

let serve ~env ~registry ~listener =
  serve_with
    ~env
    ~registry
    ~promote_waiting_reads:false
    ~group_planning_writes:false
    ~handle_signals:false
    ~listen:(fun _ -> listener)
    ~on_ready:ignore
;;

let run_with_scheduling
      ~group_planning_writes
      ~promote_waiting_reads
      ~env
      ~registry
      ~socket
  =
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
        ~env
        ~registry
        ~promote_waiting_reads
        ~group_planning_writes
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

let run_with_read_scheduling = run_with_scheduling ~group_planning_writes:false
let run = run_with_read_scheduling ~promote_waiting_reads:false
