open Core
open Workgraph
module Gate = Scheduling_test.Gate

module Coalescing_clock = struct
  type t =
    { original : Eio.Time.Mono.ty Eio.Resource.t
    ; gates : Gate.t Queue.t
    }

  let now t = Eio.Time.Mono.now t.original

  let sleep_until t at =
    (* There are no promoted reads or buffered history writes in this
       fixture. Requested holds therefore apply to index scheduler sleeps. *)
    match Queue.dequeue t.gates with
    | Some gate -> Gate.enter gate
    | None -> Eio.Time.Mono.sleep_until t.original at
  ;;

  let handler =
    Eio.Time.Pi.clock
      (module struct
        type nonrec t = t
        type time = Mtime.t

        let now = now
        let sleep_until = sleep_until
      end)
  ;;

  let create (env : Eio_unix.Stdenv.base) =
    let original = (env#mono_clock :> Eio.Time.Mono.ty Eio.Resource.t) in
    let t = { original; gates = Queue.create () } in
    let env : Eio_unix.Stdenv.base =
      object
        method stdin = env#stdin
        method stdout = env#stdout
        method stderr = env#stderr
        method net = env#net
        method domain_mgr = env#domain_mgr
        method process_mgr = env#process_mgr
        method clock = env#clock
        method mono_clock = Eio.Resource.T (t, handler)
        method fs = env#fs
        method cwd = env#cwd
        method secure_random = env#secure_random
        method debug = env#debug
        method backend_id = env#backend_id
      end
    in
    t, env
  ;;

  let hold_next t =
    let gate = Gate.create () in
    Gate.arm gate;
    Queue.enqueue t.gates gate;
    gate
  ;;
end

let data = Scheduling_test.Harness.data
let ok = Disk.unwrap

let get_ticket_ids data =
  Json.field data "items"
  |> Json.list
  |> List.map ~f:(fun item -> Json.field item "ticket_id" |> Json.text)
;;

let get_search_ids data =
  Json.field data "items"
  |> Json.list
  |> List.map ~f:(fun item ->
    Json.field (Json.field item "source") "ticket_id" |> Json.text)
;;

let check_search response ~revision ~ids =
  let payload = data response in
  [%test_result: int]
    (Json.field payload "index_revision" |> Json.integer)
    ~expect:revision;
  [%test_result: string list] (get_search_ids payload) ~expect:ids
;;

let check_closed response =
  let problem = Json.field (Json.field response "error") "data" in
  [%test_result: string]
    (Json.field problem "kind" |> Json.text)
    ~expect:"Workspace_closed"
;;

let%expect_test
    "Unix search requests respect index freshness, coalescing and workspace generations"
  =
  Scheduling_test.with_root (fun env root ->
    let clock, env = Coalescing_clock.create env in
    Eio.Switch.run (fun sw ->
      let path = root ^ "/s" in
      let addr = `Unix path in
      let listener =
        Platform.listen_unix ~sw ~path ~backlog:16 ~on_cleanup_error:failwith
      in
      let serve =
        Eio.Fiber.fork_promise ~sw (fun () ->
          Service.serve ~env ~registry:(root ^ "/registry") ~listener)
      in
      let send method_ params =
        let request = Service_test.request method_ params in
        let flow = Eio.Net.connect ~sw env#net addr in
        Framing.write flow request;
        Eio.Fiber.fork_promise ~sw (fun () ->
          Exn.protect
            ~finally:(fun () -> Eio.Resource.close flow)
            ~f:(fun () -> Framing.read flow))
      in
      let call method_ params = send method_ params |> Eio.Promise.await_exn in
      let scope = [ "workspace_id", Json.string "indexed" ] in
      let write method_ key params =
        let result =
          call
            method_
            (scope
             @ [ "actor_id", Json.string "agent"; "mutation_id", Json.string key ]
             @ params)
        in
        Json.field result "result"
        |> Api_response.of_json
        |> ok
        |> Api_response.require_durable
        |> ok
      in
      let ticket id =
        write
          "ticket.create"
          id
          [ "ticket_id", Json.string id; "title", Json.string ("Needle " ^ id) ]
      in
      let search freshness =
        send
          "search.query"
          (scope
           @ [ "text", Json.string "needle"
             ; "kinds", `Array [ Json.string "ticket" ]
             ; "freshness", Json.string freshness
             ])
      in
      let load () = call "daemon.load" [] |> data in
      let queued () = Json.field (load ()) "queued_operations" |> Json.integer in
      let rec await_queued count =
        if queued () < count
        then (
          Eio.Fiber.yield ();
          await_queued count)
      in
      let check_ticket_read ids =
        [%test_result: string list]
          (call "ticket.list" scope |> data |> get_ticket_ids)
          ~expect:ids
      in
      write
        "workspace.create"
        "create"
        [ "name", Json.string "Indexed"; "root", Json.string (root ^ "/workspace") ];
      ticket "one";
      check_search
        (search "published" |> Eio.Promise.await_exn)
        ~revision:1
        ~ids:[ "one" ];
      let update = Coalescing_clock.hold_next clock in
      ticket "two";
      Gate.await update;
      let waiting = search "published" in
      await_queued 1;
      [%test_result: bool] (Eio.Promise.is_resolved waiting) ~expect:false;
      (* The only search slot is free while the published request waits. *)
      check_search (search "indexed" |> Eio.Promise.await_exn) ~revision:1 ~ids:[ "one" ];
      ticket "three";
      ticket "four";
      check_ticket_read [ "four"; "one"; "three"; "two" ];
      [%test_result: bool] (Eio.Promise.is_resolved waiting) ~expect:false;
      Gate.release update;
      check_search
        (Eio.Promise.await_exn waiting)
        ~revision:4
        ~ids:[ "four"; "one"; "three"; "two" ];
      print_endline
        "stale search and newer data reads progress while published search waits";
      let departing = Coalescing_clock.hold_next clock in
      ticket "five";
      Gate.await departing;
      let during_close = search "published" in
      await_queued 1;
      write "workspace.close" "close" [];
      check_closed (Eio.Promise.await_exn during_close);
      [%test_result: int] (queued ()) ~expect:0;
      let cold = Coalescing_clock.hold_next clock in
      write "workspace.open" "reopen" [];
      Gate.await cold;
      let after_open = search "indexed" in
      await_queued 1;
      Gate.release departing;
      check_ticket_read [ "five"; "four"; "one"; "three"; "two" ];
      ticket "six";
      [%test_result: bool] (Eio.Promise.is_resolved after_open) ~expect:false;
      Gate.release cold;
      check_search
        (Eio.Promise.await_exn after_open)
        ~revision:6
        ~ids:[ "five"; "four"; "one"; "six"; "three"; "two" ];
      let rec await_no_reservations () =
        let sample = load () in
        let count field = Json.field sample field |> Json.integer in
        (* Only the monitoring request itself remains connected and charged. *)
        if count "connections" <> 1 || count "queued_operations" <> 0
        then (
          Eio.Fiber.yield ();
          await_no_reservations ())
      in
      await_no_reservations ();
      ignore (call "daemon.shutdown" [] |> data : Jsonaf.t);
      Eio.Promise.await_exn serve;
      print_endline
        "close wakes the old waiter and reopened reads wait for their own complete index"));
  [%expect
    {|
    stale search and newer data reads progress while published search waits
    close wakes the old waiter and reopened reads wait for their own complete index
    |}]
;;

let%expect_test "in-flight index build has one coalesced successor" =
  Scheduling_test.with_root (fun _env _root ->
    Eio.Switch.run (fun sw ->
      let workspace = Id.Workspace.of_string "index" |> ok in
      let actor = Id.Actor.of_string "agent" |> ok in
      let zero = State.empty ~workspace ~name:"Index" |> ok in
      let write state id =
        let command =
          Domain_command.Ticket_create
            { id = Id.Ticket.of_string id |> ok
            ; title = "Needle " ^ id
            ; description = ""
            ; project = None
            ; parent = None
            ; milestone = None
            }
        in
        match
          State.prepare_submission
            ~defer_search_index:true
            state
            command
            ~actor
            ~timestamp:"now"
          |> ok
        with
        | State.Submission.Prepared prepared -> State.candidate prepared
        | State.Submission.Observed _ -> failwith "expected a durable ticket creation"
      in
      let first = Gate.create () in
      Gate.arm first;
      let built = ref [] in
      let build ~previous target =
        built := State.revision target :: !built;
        Gate.enter first;
        State.index_search_since ~previous target
      in
      let indexer = Planning_indexer.create ~sw ~coalesce:ignore ~build zero in
      let one = write zero "one" in
      Planning_indexer.publish indexer one;
      Gate.await first;
      let two = write one "two" in
      Planning_indexer.publish indexer two;
      let three = write two "three" in
      Planning_indexer.publish indexer three;
      let published =
        Eio.Fiber.fork_promise ~sw (fun () -> Planning_indexer.capture indexer ~through:3)
      in
      [%test_result: bool] (Eio.Promise.is_resolved published) ~expect:false;
      [%test_result: int]
        (Planning_indexer.capture indexer ~through:0 |> ok |> State.revision)
        ~expect:0;
      Gate.release first;
      [%test_result: int]
        (Eio.Promise.await_exn published |> ok |> State.revision)
        ~expect:3;
      [%test_result: int list] (List.rev !built) ~expect:[ 1; 3 ];
      Planning_indexer.close indexer;
      print_endline "the pending successor replaces intermediate revisions"));
  [%expect {| the pending successor replaces intermediate revisions |}]
;;
