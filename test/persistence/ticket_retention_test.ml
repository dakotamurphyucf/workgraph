open Core
open Workgraph

let ok = Disk.unwrap
let actor = Group_test.actor
let workspace = Group_test.workspace
let id name = Id.Ticket.of_string name |> ok
let old_time = "2024-01-01T00:00:00Z"
let new_time = "2024-01-03T00:00:00Z"
let cutoff_unix_ms = 1_704_153_600_000L

let prepare state ~timestamp method_ params =
  let params = Json.parse params |> ok in
  let command = Domain_command.decode ~method_ ~params |> ok in
  State.prepare state command ~actor ~timestamp |> ok
;;

let transact store state ~key ~timestamp method_ params =
  let prepared = prepare state ~timestamp method_ params in
  let response =
    Store.commit store ~prepared ~key:("agent:" ^ key) ~request_hash:(Json.hash key) |> ok
  in
  State.candidate prepared, response
;;

let query state method_ params =
  State.query state ~method_ ~params:(Json.parse params |> ok)
  |> ok
  |> fun response -> Json.field response "data"
;;

let read_ticket state params = Json.field (query state "ticket.read" params) "ticket"

let eligible store state =
  Store.ticket_retention_candidates store ~state ~cutoff_unix_ms
  |> ok
  |> List.filter ~f:Ticket_retention.Candidate.eligible
;;

let archive store state ~destination candidates =
  Store.archive_tickets
    store
    ~state
    ~destination
    ~candidates
    ~cutoff_unix_ms
    ~actor
    ~timestamp:new_time
;;

let assert_error expected = function
  | Ok _ -> failwith "operation unexpectedly succeeded"
  | Error (problem : Problem.t) ->
    if not (Problem.equal_kind expected problem.kind)
    then failwith (Problem.wire_name problem.kind ^ ": " ^ problem.message)
;;

let%expect_test
    "cold tickets retain graph, completion evidence, receipts and portable replay"
  =
  Group_test.with_directory (fun ~sw ~fs ~base ->
    let root = base ^ "/workspace" in
    let destination = base ^ "/cold" in
    Eio.Path.mkdir ~perm:0o700 Eio.Path.(fs / destination);
    Group_test.create ~fs ~root;
    let prerequisite = {|{"ticket_id":"prerequisite"}|} in
    let dependent = {|{"ticket_id":"dependent"}|} in
    let historical_read, original_response =
      Group_test.with_store ~sw ~fs ~root (fun store state ->
        let state, response =
          transact
            store
            state
            ~key:"initial"
            ~timestamp:old_time
            "transaction.apply"
            {|
              {"operations":[
                {"method":"ticket.create","params":{"ticket_id":"dependent","title":"Dependent"}},
                {"method":"ticket.create","params":{"ticket_id":"prerequisite","title":"Verified prototype","parent_ticket_id":"dependent"}},
                {"method":"dependency.add","params":{"ticket_id":"dependent","prerequisite_id":"prerequisite"}},
                {"method":"related.add","params":{"ticket_id":"prerequisite","related_id":"dependent","expected_revision":"1","related_expected_revision":"2"}},
                {"method":"ticket.start","params":{"ticket_id":"prerequisite","expected_revision":"2"}},
                {"method":"ticket.finish","params":{"ticket_id":"prerequisite","token":"1","evidence":"verified prototype evidence"}}
              ]}
            |}
        in
        let selected = eligible store state in
        assert (List.length selected = 1);
        assert (State.hot_ticket_count state = 2);
        let cold, report = archive store state ~destination selected |> ok in
        assert (report.archived_tickets = 1 && report.archive_bytes > 0);
        assert (report.reclaimed_bytes = 0 && report.workspace_revision = 2);
        assert (State.hot_ticket_count cold = 1);
        assert (State.hot_ticket_count state = 2);
        let read = read_ticket state prerequisite in
        assert (
          String.equal
            (Json.canonical read)
            (Json.canonical (read_ticket cold prerequisite)));
        assert (
          String.equal
            (Json.canonical (query state "ticket.readiness" dependent))
            (Json.canonical (query cold "ticket.readiness" dependent)));
        let frozen =
          Store.read_ticket_archive
            store
            ~state:cold
            ~destination
            ~ticket:(id "prerequisite")
          |> ok
        in
        assert (
          String.equal
            (Json.text (Json.field (Json.field frozen "ticket") "display_key"))
            "WG-2");
        read, response)
    in
    Group_test.with_store ~sw ~fs ~root (fun store cold ->
      assert (State.hot_ticket_count cold = 1);
      assert (
        String.equal
          (Json.canonical (read_ticket cold prerequisite))
          (Json.canonical historical_read));
      let previous =
        Option.value_exn (Store.lookup_receipt store ~key:"agent:initial" |> ok)
      in
      assert (
        String.equal (Json.canonical original_response) (Json.canonical previous.response));
      let context = query cold "ticket.context" prerequisite |> Json.canonical in
      assert (String.is_substring context ~substring:"verified prototype evidence");
      let reopened, _ =
        transact
          store
          cold
          ~key:"reopen"
          ~timestamp:new_time
          "ticket.reopen"
          {|{"ticket_id":"prerequisite","expected_revision":"4","reason":"retest after relocation"}|}
      in
      assert (State.hot_ticket_count reopened = 2);
      let ready = query reopened "ticket.readiness" dependent in
      assert (
        not
          (String.equal
             (Json.canonical ready)
             (Json.canonical (query cold "ticket.readiness" dependent))));
      ignore
        (Store.read_ticket_archive
           store
           ~state:reopened
           ~destination
           ~ticket:(id "prerequisite")
         |> ok
         : Jsonaf.t);
      let export = base ^ "/export" in
      ignore (Store.export store ~state:reopened ~destination:export |> ok : Jsonaf.t);
      let verified = Snapshot.verify ~fs ~directory:export |> ok in
      let restored = base ^ "/restored" in
      Snapshot.copy_portable verified ~fs ~destination:restored |> ok;
      Group_test.with_store ~sw ~fs ~root:restored (fun restored state ->
        assert (State.hot_ticket_count state = 2);
        let restored_receipt =
          Option.value_exn (Store.lookup_receipt restored ~key:"agent:initial" |> ok)
        in
        assert (
          String.equal
            (Json.canonical original_response)
            (Json.canonical restored_receipt.response)))));
  print_endline
    "verified cold projection, intact graph and evidence, exact portable retries";
  [%expect
    {| verified cold projection, intact graph and evidence, exact portable retries |}]
;;

let%expect_test
    "ticket retention revalidates linked sessions and fails closed on archive faults"
  =
  Group_test.with_directory (fun ~sw ~fs ~base ->
    let root = base ^ "/workspace" in
    let destination = base ^ "/cold" in
    Group_test.create ~fs ~root;
    Group_test.with_store ~sw ~fs ~root (fun store state ->
      let state, _ =
        transact
          store
          state
          ~key:"done"
          ~timestamp:old_time
          "transaction.apply"
          {|
            {"operations":[
              {"method":"ticket.create","params":{"ticket_id":"task","title":"Done"}},
              {"method":"ticket.start","params":{"ticket_id":"task","expected_revision":"1"}},
              {"method":"ticket.finish","params":{"ticket_id":"task","token":"1","evidence":"observed"}}
            ]}
          |}
      in
      let selected = eligible store state in
      assert (List.length selected = 1);
      assert_error Storage_unavailable (archive store state ~destination selected);
      assert (State.revision state = 1);
      let session = Session_id.of_string "related" |> ok in
      let metadata =
        Session.create
          ~workspace
          ~id:session
          ~title:"Related active work"
          ~actor
          ~scopes:[ Ticket (id "task") ]
          ()
        |> ok
      in
      let modify_history f = ignore (Store.with_history store ~f |> ok : Jsonaf.t) in
      modify_history (fun history ->
        Session_store.create
          history
          metadata
          ~key:"agent:session"
          ~request_hash:(Json.hash "session"));
      let candidates =
        Store.ticket_retention_candidates store ~state ~cutoff_unix_ms |> ok
      in
      let candidate = List.hd_exn candidates in
      assert (
        List.mem
          candidate.exclusions
          Active_session
          ~equal:Ticket_retention.Exclusion.equal);
      assert_error Conflict (archive store state ~destination selected);
      modify_history (fun history ->
        Session_store.archive
          history
          ~session
          ~key:"agent:close"
          ~request_hash:(Json.hash "close"));
      Eio.Path.mkdir ~perm:0o700 Eio.Path.(fs / destination);
      let cold, _ = archive store state ~destination selected |> ok in
      let entry = Option.value_exn (State.ticket_archive cold (id "task")) in
      let path =
        Eio.Path.(
          fs
          / destination
          / Id.Workspace.to_string workspace
          / "tickets"
          / (entry.digest ^ ".json"))
      in
      Eio.Path.unlink path;
      assert_error
        Storage_unavailable
        (Store.read_ticket_archive store ~state:cold ~destination ~ticket:(id "task"));
      Disk.write_new path "corrupt";
      assert_error
        Corrupt_store
        (Store.read_ticket_archive store ~state:cold ~destination ~ticket:(id "task"));
      ignore (query cold "ticket.read" {|{"ticket_id":"task"}|} : Jsonaf.t);
      assert_error Conflict (archive store state ~destination selected)));
  print_endline
    "active linked sessions, stale captures, missing files and corruption checked";
  [%expect
    {| active linked sessions, stale captures, missing files and corruption checked |}]
;;

let%expect_test "cold publication can use maintenance reserve and recovers a hot slot" =
  Group_test.with_directory (fun ~sw ~fs ~base ->
    let root = base ^ "/workspace" in
    let destination = base ^ "/archive" in
    Group_test.create ~fs ~root;
    Eio.Path.mkdir ~perm:0o700 Eio.Path.(fs / destination);
    let profile =
      List.fold
        [ Admission.Limit.Tickets; Planning_commits ]
        ~init:Admission.Profile.default
        ~f:(fun profile meter -> Admission.Profile.set profile meter ~maximum:1 |> ok)
    in
    Store.set_capacity ~sw ~fs ~root profile |> ok;
    Group_test.with_store ~sw ~fs ~root (fun store state ->
      let state, _ =
        transact
          store
          state
          ~key:"first"
          ~timestamp:old_time
          "transaction.apply"
          {|
            {"operations":[
              {"method":"ticket.create","params":{"ticket_id":"first","title":"First"}},
              {"method":"ticket.start","params":{"ticket_id":"first","expected_revision":"1"}},
              {"method":"ticket.finish","params":{"ticket_id":"first","token":"1","evidence":"verified"}}
            ]}
          |}
      in
      assert (State.hot_ticket_count state = 1);
      let cold, _ = archive store state ~destination (eligible store state) |> ok in
      assert (State.revision cold = 2);
      assert (State.hot_ticket_count cold = 0));
    let profile = Admission.Profile.set profile Planning_commits ~maximum:10 |> ok in
    Store.set_capacity ~sw ~fs ~root profile |> ok;
    Group_test.with_store ~sw ~fs ~root (fun store state ->
      let next, _ =
        transact
          store
          state
          ~key:"second"
          ~timestamp:new_time
          "ticket.create"
          {|{"ticket_id":"second","title":"Second"}|}
      in
      assert (State.hot_ticket_count next = 1);
      let ticket = read_ticket next {|{"ticket_id":"second"}|} in
      assert (String.equal (Json.text (Json.field ticket "display_key")) "WG-2")));
  print_endline "bounded maintenance reserve and durable hot-slot recovery verified";
  [%expect {| bounded maintenance reserve and durable hot-slot recovery verified |}]
;;
