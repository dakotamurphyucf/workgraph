open Core
open Workgraph

let ok = Disk.unwrap
let request = Service_test.request

module Gate = struct
  type t =
    { armed : bool Atomic.t
    ; entered : unit Eio.Promise.t
    ; notify_entered : unit Eio.Promise.u
    ; released : bool Atomic.t
    ; release : unit Eio.Promise.t
    ; allow : unit Eio.Promise.u
    }

  let create () =
    let entered, notify_entered = Eio.Promise.create () in
    let release, allow = Eio.Promise.create () in
    { armed = Atomic.make false
    ; entered
    ; notify_entered
    ; released = Atomic.make false
    ; release
    ; allow
    }
  ;;

  let arm t = Atomic.set t.armed true

  let enter t =
    if Atomic.compare_and_set t.armed true false
    then (
      Eio.Promise.resolve t.notify_entered ();
      Eio.Promise.await t.release)
  ;;

  let await t = Eio.Promise.await t.entered

  let release t =
    Atomic.set t.released true;
    Eio.Promise.resolve t.allow ()
  ;;
end

let with_root f =
  Eio_main.run (fun env ->
    let fs = Eio.Stdenv.fs env in
    let nonce = Cstruct.create 16 in
    Eio.Flow.read_exact (Eio.Stdenv.secure_random env) nonce;
    let root = "/tmp/workgraph-scheduling-" ^ Json.hash (Cstruct.to_string nonce) in
    Disk.ensure_directory Eio.Path.(fs / root);
    let root = Platform.realpath root in
    Exn.protect
      ~finally:(fun () -> Eio.Path.rmtree Eio.Path.(fs / root))
      ~f:(fun () ->
        Eio.Time.with_timeout_exn (Eio.Stdenv.clock env) 10. (fun () -> f env root)))
;;

let decorated_env ?stderr (env : Eio_unix.Stdenv.base) fs : Eio_unix.Stdenv.base =
  object
    method stdin = env#stdin
    method stdout = env#stdout
    method stderr = Option.value stderr ~default:env#stderr
    method net = env#net
    method domain_mgr = env#domain_mgr
    method process_mgr = env#process_mgr
    method clock = env#clock
    method mono_clock = env#mono_clock
    method fs = fs
    method cwd = env#cwd
    method secure_random = env#secure_random
    method debug = env#debug
    method backend_id = env#backend_id
  end
;;

module Harness = struct
  type flow = [ Eio.Flow.two_way_ty | Eio.Resource.close_ty ] Eio.Resource.t

  type t =
    { connect : unit -> flow
    ; finished : unit Eio.Promise.or_exn
    }

  let run ?(history_durability = History_command.Durable) env root f =
    Eio.Switch.run (fun sw ->
      let incoming = Eio.Stream.create 64 in
      let finished =
        Eio.Fiber.fork_promise ~sw (fun () ->
          Service.serve_with_history_policy
            ~history_durability
            ~env
            ~registry:(root ^ "/registry")
            ~listener:(Memory_transport.listener incoming))
      in
      let connect () = (Memory_transport.connect incoming :> flow) in
      f { connect; finished })
  ;;

  let submit t method_ params =
    let flow = t.connect () in
    Framing.write flow (request method_ params);
    flow
  ;;

  let response flow =
    Exn.protect
      ~finally:(fun () -> Eio.Resource.close flow)
      ~f:(fun () -> Framing.read flow)
  ;;

  let data response =
    match Json.optional response "result" with
    | Some result -> Api_response.of_json result |> ok |> Api_response.data
    | None -> failwith (Json.canonical response)
  ;;

  let call t method_ params = submit t method_ params |> response
  let read t method_ params = call t method_ params |> data
  let scope = [ "workspace_id", Json.string "history" ]

  let mutate t method_ key params =
    let response =
      call
        t
        method_
        (scope
         @ [ "actor_id", Json.string "agent"; "mutation_id", Json.string key ]
         @ params)
    in
    let result = Api_response.of_json (Json.field response "result") |> ok in
    Api_response.require_durable result |> ok;
    Api_response.data result
  ;;

  let rejected t method_ key params =
    let response =
      call
        t
        method_
        (scope
         @ [ "actor_id", Json.string "agent"; "mutation_id", Json.string key ]
         @ params)
    in
    Json.field (Json.field (Json.field response "error") "data") "kind" |> Json.text
  ;;

  let create t root =
    ignore
      (mutate
         t
         "workspace.create"
         "workspace"
         [ "name", Json.string "History"; "root", Json.string (root ^ "/workspace") ]
       : Jsonaf.t);
    ignore
      (mutate
         t
         "session.create"
         "session"
         [ "session_id", Json.string "chat"; "title", Json.string "Chat" ]
       : Jsonaf.t)
  ;;

  let event ~client_id text =
    Session_event.Input.create
      ~client_id
      ~phase:"completed"
      ~attachments:[]
      ~role:"tool"
      ~kind:"result"
      ~payload:(Inline "opaque-body")
      ~searchable_text:(Inline text)
      ()
    |> ok
    |> Api_codec.encode History_wire.input
    |> ok
  ;;

  let append_events ~key t events =
    ignore
      (mutate
         t
         "session.append"
         ("append-" ^ key)
         [ "session_id", Json.string "chat"; "events", `Array events ]
       : Jsonaf.t)
  ;;

  let append ?(key = "one") ?(text = "needle") t =
    append_events ~key t [ event ~client_id:key text ]
  ;;

  let search t = submit t "history.search" (scope @ [ "text", Json.string "needle" ])
  let barrier t = ignore (read t "daemon.health" [] : Jsonaf.t)

  let shutdown t =
    ignore (read t "daemon.shutdown" [] : Jsonaf.t);
    Eio.Promise.await_exn t.finished
  ;;
end

(* Use an uncached document so each admitted search performs the observable
   blob read on which the deterministic scheduling fixtures synchronize. *)
let streamed_text = String.make (32 * 1024) 'x' ^ "needle"
let segment_path root = root ^ "/workspace/history/journal.v1.wgs"
let is_segment root path = String.equal path (segment_path root)

let blob_offsets env root =
  let segment = Eio.Path.(Eio.Stdenv.fs env / segment_path root) in
  let metadata = Eio.Path.stat ~follow:false segment in
  let through = Optint.Int63.to_int metadata.size in
  let offsets = ref String.Map.empty in
  History_segment.scan segment ~through ~f:(fun entries ->
    List.iter entries ~f:(fun ((location : History_segment.location), _) ->
      match location.kind with
      | Batch -> ()
      | Blob -> offsets := Map.set !offsets ~key:location.digest ~data:location.offset))
  |> ok;
  !offsets
;;

let blob_offset offsets text = Map.find_exn offsets (Json.hash text)

let reads_blob root target path offset =
  is_segment root path && offset = Atomic.get target
;;

let%expect_test "published history search captures and replies during an active append" =
  with_root (fun env root ->
    let publication = Gate.create () in
    let next_publication = Gate.create () in
    let reading = Gate.create () in
    let streamed_offset = Atomic.make (-1) in
    let fs =
      Scheduler_fs.wrap
        ~before_sync:(fun path ->
          if is_segment root path
          then (
            Gate.enter publication;
            Gate.enter next_publication))
        ~before_pread:(fun path offset ->
          if reads_blob root streamed_offset path offset then Gate.enter reading)
        (Eio.Stdenv.fs env)
    in
    Harness.run (decorated_env env fs) root (fun t ->
      let capture response =
        Json.field (Json.field (Json.field response "result") "meta") "history_capture"
      in
      let sequence response = Json.field (capture response) "sequence" |> Json.integer in
      let hits response =
        let data = Harness.data response in
        assert (String.equal (Json.canonical (Json.field data "index_complete")) "true");
        Json.field data "items" |> Json.list |> List.length
      in
      let search_params = Harness.scope @ [ "text", Json.string "needle" ] in
      let published_params = ("freshness", Json.string "published") :: search_params in
      Harness.create t root;
      Harness.append ~text:streamed_text t;
      Atomic.set streamed_offset (blob_offset (blob_offsets env root) streamed_text);
      let before =
        Harness.call t "session.get" (Harness.scope @ [ "session_id", Json.string "chat" ])
      in
      Eio.Switch.run (fun sw ->
        Gate.arm publication;
        let writing =
          Eio.Fiber.fork_promise ~sw (fun () ->
            Harness.append ~key:"two" ~text:"needle two" t)
        in
        Gate.await publication;
        let published = Harness.call t "history.search" published_params in
        printf
          "cold published exact=%b hits=%d before write=%b\n"
          (String.equal
             (Json.canonical (capture published))
             (Json.canonical (capture before)))
          (hits published)
          (not (Atomic.get publication.released));
        let current = Harness.submit t "history.search" search_params in
        let pinned =
          Harness.submit
            t
            "history.search"
            (("head", Json.field (capture before) "head") :: published_params)
        in
        let rec await_queued () =
          let count =
            Harness.read t "daemon.load" []
            |> Fn.flip Json.field "queued_operations"
            |> Json.integer
          in
          if count < 2
          then (
            Eio.Fiber.yield ();
            await_queued ())
        in
        await_queued ();
        Gate.release publication;
        Eio.Promise.await_exn writing;
        let current = Harness.response current in
        let pinned = Harness.response pinned in
        printf
          "current hits=%d advanced=%b\n"
          (hits current)
          (sequence current > sequence before);
        printf
          "explicit pin hits=%d exact=%b\n"
          (hits pinned)
          (sequence pinned = sequence before));
      ignore (Harness.mutate t "workspace.close" "close" [] : Jsonaf.t);
      ignore (Harness.mutate t "workspace.open" "reopen" [] : Jsonaf.t);
      let reopened = Harness.call t "history.search" published_params in
      printf
        "reopened hits=%d current=%b\n"
        (hits reopened)
        (sequence reopened > sequence before);
      Eio.Switch.run (fun sw ->
        Gate.arm next_publication;
        let writing =
          Eio.Fiber.fork_promise ~sw (fun () ->
            Harness.append ~key:"three" ~text:"needle three" t)
        in
        Gate.await next_publication;
        Gate.arm reading;
        let held = Harness.submit t "history.search" published_params in
        Gate.await reading;
        Gate.release next_publication;
        Eio.Promise.await_exn writing;
        printf
          "close while published read held=%s\n"
          (Harness.rejected t "workspace.close" "held-close" []);
        Gate.release reading;
        let prior = Harness.response held in
        printf
          "held reader hits=%d before next head=%b\n"
          (hits prior)
          (sequence prior = sequence reopened));
      let head_path = Eio.Path.(Eio.Stdenv.fs env / root / "workspace/HEAD.json") in
      let head_bytes = Disk.read head_path in
      Disk.replace head_path "{}";
      printf
        "planning fence=%s\n"
        (Harness.rejected
           t
           "ticket.create"
           "fence"
           [ "ticket_id", Json.string "fenced"; "title", Json.string "Fenced" ]);
      let rejected = Harness.call t "history.search" published_params in
      printf
        "published search after fence=%s\n"
        (Json.field (Json.field (Json.field rejected "error") "data") "kind" |> Json.text);
      Disk.replace head_path head_bytes;
      ignore (Harness.mutate t "workspace.close" "fenced-close" [] : Jsonaf.t);
      ignore (Harness.mutate t "workspace.open" "fenced-reopen" [] : Jsonaf.t);
      Harness.shutdown t));
  [%expect
    {|
    {"kind":"Outcome_unknown","message":"workspace requires close and recovery"}
    cold published exact=true hits=1 before write=true
    current hits=2 advanced=true
    explicit pin hits=1 exact=true
    reopened hits=2 current=true
    close while published read held=Conflict
    held reader hits=2 before next head=true
    planning fence=Conflict
    published search after fence=Outcome_unknown
    |}]
;;

let%expect_test
    "indexed search returns verified partial coverage during an exact catch-up"
  =
  with_root (fun env root ->
    let first = Gate.create () in
    let late = Gate.create () in
    let admitted = Eio.Stream.create 1 in
    let observe = Atomic.make false in
    let text sequence = sprintf "needle %d" sequence in
    let first_offset = Atomic.make (-1) in
    let late_offset = Atomic.make (-1) in
    let fs =
      Scheduler_fs.wrap
        ~before_open_in:(fun path ->
          if
            String.equal path (root ^ "/workspace/HEAD.json")
            && Atomic.compare_and_set observe true false
          then Eio.Stream.add admitted ())
        ~before_pread:(fun path offset ->
          if reads_blob root first_offset path offset then Gate.enter first;
          if reads_blob root late_offset path offset then Gate.enter late)
        (Eio.Stdenv.fs env)
    in
    Harness.run (decorated_env env fs) root (fun t ->
      Harness.create t root;
      let args = Harness.scope @ [ "text", Json.string "needle" ] in
      let indexed_args = ("freshness", Json.string "indexed") :: args in
      Harness.append_events
        ~key:"corpus"
        t
        (List.init 26 ~f:(fun i ->
           let bytes = text (i + 1) in
           Harness.event ~client_id:bytes bytes));
      let offsets = blob_offsets env root in
      Atomic.set first_offset (blob_offset offsets (text 1));
      Atomic.set late_offset (blob_offset offsets (text 23));
      Gate.arm first;
      Gate.arm late;
      let catching_up =
        Harness.submit t "history.search" (("freshness", Json.string "published") :: args)
      in
      Gate.await first;
      Atomic.set observe true;
      let query = Harness.submit t "history.search" indexed_args in
      Eio.Stream.take admitted;
      Harness.barrier t;
      Gate.release first;
      Gate.await late;
      let partial = Harness.response query in
      let data = Harness.data partial in
      let row = Json.field data "coverage" |> Json.list |> List.hd_exn in
      let indexed = Json.field row "indexed_through" |> Json.integer in
      let committed = Json.field row "committed_through" |> Json.integer in
      let missing = Json.field data "unindexed_events" |> Json.integer in
      let head =
        Json.field (Json.field (Json.field partial "result") "meta") "history_capture"
        |> Fn.flip Json.field "head"
      in
      printf
        "before exact catch-up=%b exact prefix=%b restart=%s next=%s\n"
        (not (Atomic.get late.released))
        (indexed > 0
         && indexed < committed
         && missing = committed - indexed
         && List.length (Json.list (Json.field data "items")) = indexed
         && String.equal (Json.canonical (Json.field data "index_complete")) "false")
        (Json.canonical (Json.field data "restart_after_indexing"))
        (Json.canonical (Json.field data "next"));
      Gate.release late;
      let complete name data =
        printf
          "%s complete=%s hits=%d\n"
          name
          (Json.canonical (Json.field data "index_complete"))
          (List.length (Json.list (Json.field data "items")))
      in
      complete "published" (Harness.response catching_up |> Harness.data);
      ignore (Harness.mutate t "workspace.close" "indexed-close" [] : Jsonaf.t);
      ignore (Harness.mutate t "workspace.open" "indexed-open" [] : Jsonaf.t);
      Harness.append ~key:"after-capture" t;
      complete
        "pinned indexed"
        (Harness.read t "history.search" (("head", head) :: indexed_args));
      Harness.shutdown t));
  [%expect
    {|
    before exact catch-up=true exact prefix=true restart=true next=null
    published complete=true hits=26
    pinned indexed complete=true hits=26
    |}]
;;

let%expect_test "one indexed search advances its captured tail and releases the root" =
  with_root (fun env root ->
    let tail = Gate.create () in
    let text sequence = sprintf "indexed-tail-%d" sequence in
    let last = 25 in
    let tail_offset = Atomic.make (-1) in
    let fs =
      Scheduler_fs.wrap
        ~before_pread:(fun path offset ->
          if reads_blob root tail_offset path offset then Gate.enter tail)
        (Eio.Stdenv.fs env)
    in
    Harness.run (decorated_env env fs) root (fun t ->
      Harness.create t root;
      Harness.append_events
        ~key:"target"
        t
        (List.init last ~f:(fun i ->
           let bytes = text (i + 1) in
           Harness.event ~client_id:bytes bytes));
      Atomic.set tail_offset (blob_offset (blob_offsets env root) (text last));
      Gate.arm tail;
      let args =
        Harness.scope
        @ [ "text", Json.string "indexed-tail"; "freshness", Json.string "indexed" ]
      in
      let partial = Harness.read t "history.search" args in
      Gate.await tail;
      printf
        "after one partial reply complete=%s catch-up holds root=%s\n"
        (Json.canonical (Json.field partial "index_complete"))
        (Harness.rejected t "workspace.close" "while-indexing" []);
      Gate.release tail;
      let rec close () =
        let response =
          Harness.call
            t
            "workspace.close"
            (Harness.scope
             @ [ "actor_id", Json.string "agent"
               ; "mutation_id", Json.string "after-indexing"
               ])
        in
        match Json.optional response "error" with
        | None -> print_endline "catch-up released root without another search"
        | Some error ->
          assert (
            String.equal
              (Json.text (Json.field (Json.field error "data") "kind"))
              "Conflict");
          Eio.Fiber.yield ();
          close ()
      in
      close ();
      Harness.shutdown t));
  [%expect
    {|
    after one partial reply complete=false catch-up holds root=Conflict
    catch-up released root without another search
    |}]
;;

let%expect_test
    "slow-lane saturation isolates fast reads and writes and releases disconnected pins"
  =
  with_root (fun env root ->
    let gate = Gate.create () in
    let heads = Eio.Stream.create 32 in
    let observe = Atomic.make false in
    let streamed_offset = Atomic.make (-1) in
    let fs =
      Scheduler_fs.wrap
        ~before_open_in:(fun path ->
          if Atomic.get observe && String.equal path (root ^ "/workspace/HEAD.json")
          then Eio.Stream.add heads ())
        ~before_pread:(fun path offset ->
          if reads_blob root streamed_offset path offset then Gate.enter gate)
        (Eio.Stdenv.fs env)
    in
    Harness.run (decorated_env env fs) root (fun t ->
      Harness.create t root;
      Harness.append ~text:streamed_text t;
      Atomic.set streamed_offset (blob_offset (blob_offsets env root) streamed_text);
      Atomic.set observe true;
      Gate.arm gate;
      let disconnected = Harness.search t in
      Gate.await gate;
      Eio.Stream.take heads;
      Eio.Resource.close disconnected;
      (* Each HEAD observation occurs during serialized capture preparation.
         The following health reply is a dispatcher barrier: it proves that
         request finished admission before the next request is submitted. *)
      let queued =
        List.init 15 ~f:(fun _ ->
          let flow = Harness.search t in
          Eio.Stream.take heads;
          Harness.barrier t;
          flow)
      in
      let rejected =
        Harness.call t "history.search" (Harness.scope @ [ "text", Json.string "needle" ])
      in
      printf
        "seventeenth=%s\n"
        (Json.field (Json.field (Json.field rejected "error") "data") "kind" |> Json.text);
      let payload =
        Harness.read
          t
          "history.payload"
          (Harness.scope
           @ [ ( "event_ref"
               , Session.Event_ref.to_json
                   (Session.Event_ref.create
                      ~session:(Session_id.of_string "chat" |> ok)
                      ~sequence:1
                    |> ok) )
             ])
      in
      printf
        "fast payload exact=%b\n"
        (String.equal
           (Json.field payload "bytes_base64" |> Json.text |> Base64.decode_exn)
           "opaque-body");
      let ticket =
        Harness.mutate
          t
          "ticket.create"
          "ticket"
          [ "ticket_id", Json.string "task"; "title", Json.string "Task" ]
      in
      printf "durable write=%s\n" (Json.field ticket "ticket_id" |> Json.text);
      printf
        "pinned close=%s unregister=%s\n"
        (Harness.rejected t "workspace.close" "close" [])
        (Harness.rejected t "workspace.unregister" "unregister" []);
      Atomic.set observe false;
      Gate.release gate;
      List.iter queued ~f:(fun flow ->
        let result = Harness.response flow |> Harness.data in
        match Json.field result "items" |> Json.list with
        | [ hit ] ->
          let reference =
            Api_codec.decode History_wire.event_ref (Json.field hit "event_ref") |> ok
          in
          if
            reference.sequence <> 1
            || (not (String.equal (Session_id.to_string reference.session) "chat"))
            || not
                 (String.equal
                    (Json.field hit "snippet" |> Json.text)
                    (String.make 80 'x' ^ "needle"))
          then failwith "incorrect queued search hit"
        | _ -> failwith "missing hit");
      ignore (Harness.mutate t "workspace.close" "close" [] : Jsonaf.t);
      printf "all fifteen queued replies exact; disconnected pin released\n";
      ignore (Harness.mutate t "workspace.open" "open" [] : Jsonaf.t);
      Harness.shutdown t));
  [%expect
    {|
    seventeenth=Conflict
    fast payload exact=true
    durable write=task
    pinned close=Conflict unregister=Conflict
    all fifteen queued replies exact; disconnected pin released
    |}]
;;

let%expect_test
    "shutdown drains held and queued history before closing workspace ownership"
  =
  with_root (fun env root ->
    let gate = Gate.create () in
    let heads = Eio.Stream.create 8 in
    let observe = Atomic.make false in
    let completed_reads = Atomic.make 0 in
    let closed = Atomic.make false in
    let streamed_offset = Atomic.make (-1) in
    let fs =
      Scheduler_fs.wrap
        ~before_open_in:(fun path ->
          if Atomic.get observe && String.equal path (root ^ "/workspace/HEAD.json")
          then Eio.Stream.add heads ())
        ~before_pread:(fun path offset ->
          if reads_blob root streamed_offset path offset then Gate.enter gate)
        ~after_pread:(fun path offset ->
          if reads_blob root streamed_offset path offset
          then ignore (Atomic.fetch_and_add completed_reads 1 : int))
        ~before_close_output:(fun path ->
          (* This intercepts the actual Store.close resource operation, so the
             assertion establishes ownership lifetime without a timing probe. *)
          if String.equal path (root ^ "/workspace/.local/writer.lock")
          then (
            if (not (Atomic.get gate.released)) || Atomic.get completed_reads < 2
            then failwith "workspace ownership closed before admitted read drain";
            Atomic.set closed true))
        (Eio.Stdenv.fs env)
    in
    Harness.run (decorated_env env fs) root (fun t ->
      Harness.create t root;
      Harness.append ~text:streamed_text t;
      Atomic.set streamed_offset (blob_offset (blob_offsets env root) streamed_text);
      Atomic.set observe true;
      Gate.arm gate;
      let first = Harness.search t in
      Gate.await gate;
      Eio.Stream.take heads;
      let second = Harness.search t in
      Eio.Stream.take heads;
      Harness.barrier t;
      ignore (Harness.read t "daemon.shutdown" [] : Jsonaf.t);
      printf "shutdown acknowledged while read held=%b\n" (not (Atomic.get closed));
      Atomic.set observe false;
      Gate.release gate;
      Eio.Promise.await_exn t.finished;
      Eio.Resource.close first;
      Eio.Resource.close second;
      printf
        "both admitted reads finished=%b ownership closed=%b\n"
        (Atomic.get completed_reads = 2)
        (Atomic.get closed)));
  [%expect
    {|
    shutdown acknowledged while read held=true
    both admitted reads finished=true ownership closed=true
    |}]
;;

let%expect_test "close and reopen invalidate a warmed ancestor capture before reuse" =
  with_root (fun env root ->
    let gate = Gate.create () in
    let selected = Atomic.make "" in
    let fs =
      Scheduler_fs.wrap
        ~before_open_in:(fun path ->
          if String.equal path (Atomic.get selected) then Gate.enter gate)
        (Eio.Stdenv.fs env)
    in
    Harness.run (decorated_env env fs) root (fun t ->
      Harness.create t root;
      let current =
        Harness.call t "session.get" (Harness.scope @ [ "session_id", Json.string "chat" ])
      in
      let head =
        Json.field (Json.field (Json.field current "result") "meta") "history_capture"
        |> fun capture -> Json.field capture "head"
      in
      (* Advance beyond the in-memory recent-head window so warming and
         reopening exercise the generation-scoped cold capture cache. *)
      for batch = 1 to 9 do
        Harness.append ~key:(Int.to_string batch) t
      done;
      let params = Harness.scope @ [ "session_id", Json.string "chat"; "head", head ] in
      let warm = Harness.read t "session.get" params in
      let warm_again = Harness.read t "session.get" params in
      if not (String.equal (Json.canonical warm) (Json.canonical warm_again))
      then failwith "warm ancestor changed";
      ignore (Harness.mutate t "workspace.close" "close" [] : Jsonaf.t);
      ignore (Harness.mutate t "workspace.open" "open" [] : Jsonaf.t);
      (* Arm after reopening so ordinary recovery cannot satisfy this gate.
         Reusing a previous generation's warmed ancestor would skip the read. *)
      Atomic.set selected (segment_path root);
      Gate.arm gate;
      let reopened = Harness.submit t "session.get" params in
      Gate.await gate;
      printf "reopened generation reverified ancestor batch\n";
      Gate.release gate;
      let result = Harness.response reopened |> Harness.data in
      printf
        "same immutable ancestor=%b through=%s\n"
        (String.equal (Json.canonical result) (Json.canonical warm))
        (Json.field result "through" |> Json.text);
      Harness.shutdown t));
  [%expect
    {|
    reopened generation reverified ancestor batch
    same immutable ancestor=true through=0
    |}]
;;

let%expect_test "parked feed readers leave room for a writer, and every cursor wakes" =
  with_root (fun env root ->
    Harness.run env root (fun t ->
      Harness.create t root;
      let workspace = Harness.call t "workspace.get" Harness.scope in
      let head =
        Json.field
          (Json.field (Json.field workspace "result") "meta")
          "workspace_revision"
      in
      let waits =
        List.init 80 ~f:(fun _ ->
          Harness.submit
            t
            "changes.wait"
            (Harness.scope @ [ "after", head; "timeout_ms", Json.int 5000 ]))
      in
      let rec all_admitted () =
        let load = Harness.read t "daemon.load" [] in
        if Json.integer (Json.field load "parked_observers") < List.length waits
        then (
          Eio.Fiber.yield ();
          all_admitted ())
      in
      all_admitted ();
      ignore
        (Harness.mutate
           t
           "ticket.create"
           "probe"
           [ "ticket_id", Json.string "probe"
           ; "title", Json.string "Wake parked observers"
           ]
         : Jsonaf.t);
      let exact =
        List.count waits ~f:(fun flow ->
          let data = Harness.data (Harness.response flow) in
          match Json.list (Json.field data "items") with
          | [ item ] -> Json.integer (Json.field item "revision") = Json.integer head + 1
          | _ -> false)
      in
      printf "%d observers received the committed writer revision\n" exact;
      Harness.shutdown t));
  [%expect {| 80 observers received the committed writer revision |}]
;;

let%expect_test "one busy workspace or actor leaves other callers an admission slot" =
  let ingress = Service_admission.create () in
  let request workspace actor ~f =
    Service_admission.with_request
      ingress
      ~observer:false
      ~bytes:100
      ~workspace:(Some workspace)
      ~actor
      ~f
  in
  let rec hold n workspace actor ~at_capacity =
    if n = 0
    then at_capacity ()
    else request workspace actor ~f:(fun () -> hold (n - 1) workspace actor ~at_capacity)
  in
  let report workspace actor =
    match request workspace actor ~f:(fun () -> Ok ()) with
    | Ok () -> print_endline "admitted"
    | Error error -> print_endline error.message
  in
  hold 64 "hot" (Some "worker") ~at_capacity:(fun () ->
    report "hot" (Some "worker");
    report "hot" (Some "another-worker");
    report "other" (Some "worker");
    Ok ())
  |> ok;
  hold 1024 "hot" None ~at_capacity:(fun () ->
    report "hot" (Some "worker");
    report "other" None;
    Ok ())
  |> ok;
  report "hot" (Some "worker");
  [%expect
    {|
    request not admitted: actor has 64 outstanding operations
    admitted
    admitted
    request not admitted: workspace has 1024 outstanding operations
    admitted
    admitted
    |}]
;;

let%expect_test "a detached buffered history flush leaves the planning owner available" =
  with_root (fun env root ->
    let publishing = Gate.create () in
    let fs =
      Scheduler_fs.wrap
        ~before_sync:(fun path -> if is_segment root path then Gate.enter publishing)
        (Eio.Stdenv.fs env)
    in
    Harness.run ~history_durability:Buffered (decorated_env env fs) root (fun t ->
      Harness.create t root;
      let append key =
        let event =
          Session_event.Input.create
            ~client_id:key
            ~phase:"completed"
            ~attachments:[]
            ~role:"tool"
            ~kind:"result"
            ~payload:(Inline "body")
            ()
          |> ok
          |> Api_codec.encode History_wire.input
          |> ok
        in
        Harness.call
          t
          "session.append"
          (Harness.scope
           @ [ "actor_id", Json.string "agent"
             ; "mutation_id", Json.string key
             ; "session_id", Json.string "chat"
             ; "events", `Array [ event ]
             ])
        |> Fn.flip Json.field "result"
        |> Api_response.of_json
        |> ok
      in
      let is_durable receipt = Api_response.require_durable receipt |> Result.is_ok in
      Gate.arm publishing;
      let before = append "first" in
      printf "first accepted before durability=%b\n" (not (is_durable before));
      Gate.await publishing;
      Exn.protect
        ~finally:(fun () -> Gate.release publishing)
        ~f:(fun () ->
          let ticket =
            Harness.mutate
              t
              "ticket.create"
              "plan"
              [ "ticket_id", Json.string "plan"
              ; "title", Json.string "Independent planning"
              ]
          in
          printf "durable planning=%s\n" (Json.field ticket "ticket_id" |> Json.text);
          let ticket_context =
            Harness.read
              t
              "ticket.context"
              (Harness.scope @ [ "ticket_id", Json.string "plan" ])
          in
          printf
            "ticket read=%s\n"
            (Json.field (Json.field ticket_context "ticket") "title" |> Json.text);
          let history =
            Harness.read
              t
              "session.get"
              (Harness.scope @ [ "session_id", Json.string "chat" ])
          in
          printf
            "history still through=%d\n"
            (Json.field history "through" |> Json.integer);
          printf
            "next accepted before durability=%b\n"
            (not (is_durable (append "second"))));
      let rec await_durable key =
        let result = append key in
        if is_durable result
        then Api_response.data result |> Fn.flip Json.field "through" |> Json.integer
        else (
          Eio.Time.Mono.sleep (Eio.Stdenv.mono_clock env) 0.005;
          await_durable key)
      in
      let first = await_durable "first" in
      let second = await_durable "second" in
      printf "event watermarks=%d,%d\n" first second;
      Harness.shutdown t));
  [%expect
    {|
    first accepted before durability=true
    durable planning=plan
    ticket read=Independent planning
    history still through=0
    next accepted before durability=true
    event watermarks=1,2
    |}]
;;

let%expect_test "the planning journal barrier leaves the published revision readable" =
  with_root (fun env root ->
    let publication = Gate.create () in
    let segment = root ^ "/workspace/" ^ Planning_journal.segment_name in
    let watched = Atomic.make false in
    let syncs = Atomic.make 0 in
    let fs =
      Scheduler_fs.wrap
        ~before_sync:(fun path ->
          if Atomic.get watched && String.equal path segment
          then (
            Atomic.incr syncs;
            Gate.enter publication))
        (Eio.Stdenv.fs env)
    in
    Harness.run (decorated_env env fs) root (fun t ->
      Harness.create t root;
      ignore
        (Harness.mutate
           t
           "ticket.create"
           "original"
           [ "ticket_id", Json.string "original"; "title", Json.string "Original" ]
         : Jsonaf.t);
      let parameters =
        Harness.scope
        @ [ "actor_id", Json.string "agent"
          ; "mutation_id", Json.string "next"
          ; "ticket_id", Json.string "next"
          ; "title", Json.string "Next"
          ]
      in
      let revision response =
        Json.field (Json.field (Json.field response "result") "meta") "workspace_revision"
        |> Json.integer
      in
      let list_tickets () = Harness.call t "ticket.list" Harness.scope in
      Atomic.set watched true;
      Gate.arm publication;
      let pending = Harness.submit t "ticket.create" parameters in
      Gate.await publication;
      Exn.protect
        ~finally:(fun () -> Gate.release publication)
        ~f:(fun () ->
          let pinned =
            Harness.call
              t
              "ticket.list"
              (Harness.scope @ [ "at_revision", Json.string "1" ])
          in
          printf "pinned revision=%d\n" (revision pinned));
      let response = Harness.response pending in
      Api_response.of_json (Json.field response "result")
      |> ok
      |> Api_response.require_durable
      |> ok;
      printf
        "durable revision=%d new read=%d\n"
        (revision response)
        (revision (list_tickets ()));
      let retried = Harness.call t "ticket.create" parameters in
      printf
        "exact retry=%b segment syncs=%d\n"
        (String.equal (Json.canonical response) (Json.canonical retried))
        (Atomic.get syncs);
      Harness.shutdown t));
  [%expect
    {|
    pinned revision=1
    durable revision=2 new read=2
    exact retry=true segment syncs=1
    |}]
;;

let%expect_test
    "planning searches rotate workspaces, preserve FIFO and reclaim cancelled turns"
  =
  Eio_main.run (fun _ ->
    let slots = Search_admission.create ~capacity:2 in
    Eio.Switch.run (fun sw ->
      let hold, release = Eio.Promise.create () in
      let hold_one () =
        Eio.Fiber.fork ~sw (fun () ->
          Search_admission.with_slot slots ~workspace:"occupied" ~f:(fun () ->
            Eio.Promise.await hold))
      in
      hold_one ();
      hold_one ();
      let enqueue workspace id =
        Eio.Fiber.fork ~sw (fun () ->
          Search_admission.with_slot slots ~workspace ~f:(fun () -> print_endline id))
      in
      enqueue "a" "a1";
      enqueue "a" "a2";
      enqueue "b" "b1";
      Eio.Fiber.first
        (fun () ->
           Search_admission.with_slot slots ~workspace:"cancelled" ~f:(fun () ->
             failwith "unexpected grant"))
        (fun () -> ());
      enqueue "b" "b2";
      enqueue "c" "c1";
      Eio.Promise.resolve release ()));
  [%expect
    {|
    a1
    b1
    c1
    a2
    b2
    |}]
;;
