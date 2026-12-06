open Core
open Workgraph

let ok = Disk.unwrap
let policy fields = Api_codec.decode Retention_policy.codec (Json.obj fields) |> ok

let%expect_test "retention policy validates bounds and applies separate pressure bands" =
  let open Retention_policy in
  let profile =
    List.fold
      [ Admission.Limit.History_commits; Tickets ]
      ~init:Admission.Profile.default
      ~f:(fun profile meter -> Admission.Profile.set profile meter ~maximum:100 |> ok)
  in
  let meter kind used = Admission.create ~profile kind ~used |> ok in
  let history_only =
    [ meter History_commits 80; meter Tickets 64; meter Planning_commits 100_000 ]
  in
  let above_water = pressure default ~was_active:false history_only in
  assert (above_water.history && not above_water.tickets);
  let between = [ meter History_commits 65; meter Tickets 79 ] in
  let inactive = pressure default ~was_active:false between in
  let active = pressure default ~was_active:true between in
  assert (not (inactive.history || inactive.tickets));
  assert (active.history && active.tickets);
  let rejects fields =
    Result.is_error (Api_codec.decode codec (Json.obj (("enabled", `True) :: fields)))
  in
  assert (rejects [ "destination", Json.string "relative" ]);
  assert (rejects [ "high_percent", Json.int 65 ]);
  assert (rejects [ "max_items", Json.int 0 ]);
  assert (rejects [ "pinned_sessions", `Array [ Json.string "s"; Json.string "s" ] ]);
  assert (Int64.equal (cutoff_unix_ms default ~now_unix_ms:0L) 0L);
  print_endline "policy bounds and family watermarks verified";
  [%expect {| policy bounds and family watermarks verified |}]
;;

let%expect_test "retention preview checks capacity, pins, age, budget and disk reserve" =
  Group_test.with_directory (fun ~sw ~fs ~base ->
    let root = base ^ "/workspace" in
    let destination = base ^ "/archive" in
    Group_test.create ~fs ~root;
    Eio.Path.mkdir ~perm:0o700 Eio.Path.(fs / destination);
    let source_space = Platform.Filesystem_space.inspect ~fs ~path:root |> ok in
    let destination_space =
      Platform.Filesystem_space.inspect ~fs ~path:destination |> ok
    in
    assert (Int64.equal source_space.device destination_space.device);
    assert (Int64.(source_space.available_bytes > 0L));
    assert (
      Result.is_error (Platform.Filesystem_space.inspect ~fs ~path:(base ^ "/missing")));
    Group_test.with_store ~sw ~fs ~root (fun store state ->
      let state, _ =
        Ticket_retention_test.transact
          store
          state
          ~key:"terminal"
          ~timestamp:Ticket_retention_test.old_time
          "transaction.apply"
          {|
            {"operations":[
              {"method":"ticket.create","params":{"ticket_id":"task","title":"Done"}},
              {"method":"ticket.start","params":{"ticket_id":"task","expected_revision":"1"}},
              {"method":"ticket.finish","params":{"ticket_id":"task","token":"1","evidence":"verified"}}
            ]}
          |}
      in
      let add_session name ~at ~scopes =
        let session = Session_id.of_string name |> ok in
        let metadata =
          Session.create
            ~workspace:Group_test.workspace
            ~id:session
            ~title:name
            ~actor:Group_test.actor
            ?created_at_unix_ms:at
            ~scopes
            ()
          |> ok
        in
        Store.with_history store ~f:(fun history ->
          let key = "agent:create-" ^ name in
          ignore
            (Session_store.create history metadata ~key ~request_hash:(Json.hash key)
             |> ok
             : Jsonaf.t);
          let key = "agent:archive-" ^ name in
          Session_store.archive history ~session ~key ~request_hash:(Json.hash key))
        |> ok
        |> ignore
      in
      add_session
        "pinned-scope"
        ~at:(Some 1L)
        ~scopes:[ Ticket (Ticket_retention_test.id "task") ];
      add_session "second" ~at:(Some 3L) ~scopes:[];
      add_session "first" ~at:(Some 2L) ~scopes:[];
      add_session "unknown" ~at:None ~scopes:[];
      let history = Store.history_capture store |> ok in
      let now_unix_ms = 1_704_240_000_000L in
      let preview ?cohort policy =
        let cutoff_unix_ms = Retention_policy.cutoff_unix_ms policy ~now_unix_ms in
        let tickets =
          Store.ticket_retention_candidates store ~state ~cutoff_unix_ms |> ok
        in
        Retention_preview.create
          ?cohort
          policy
          ~forced:true
          ~pressure:{ history = false; tickets = false }
          ~now_unix_ms
          ~state
          ~history
          ~tickets
          ~source_space:(Some source_space)
          ~destination_space:(Some destination_space)
      in
      let fields =
        [ "enabled", `True
        ; "destination", Json.string destination
        ; "max_items", Json.int 1
        ; "min_age_days", Json.int 0
        ; "pinned_tickets", `Array [ Json.string "task" ]
        ]
      in
      let observed = preview (policy (("reserve_bytes", Json.int64 0L) :: fields)) in
      assert (Retention_preview.equal_status Ready (Retention_preview.status observed));
      assert (
        List.equal
          Session_id.equal
          (Set.to_list (Retention_preview.sessions observed))
          [ Session_id.of_string "first" |> ok ]);
      assert (List.is_empty (Retention_preview.tickets observed));
      let second = Session_id.of_string "second" |> ok in
      let resumed =
        preview
          ~cohort:
            { sessions = Session_id.Set.singleton second; tickets = Id.Ticket.Map.empty }
          (policy (("reserve_bytes", Json.int64 0L) :: fields))
      in
      assert (
        Set.equal (Retention_preview.sessions resumed) (Session_id.Set.singleton second));
      assert ((Retention_preview.history_estimate observed).copy_bytes > 0);
      let summary = Retention_preview.to_json observed in
      let exclusions =
        Json.field (Json.field summary "history_candidates") "exclusions"
      in
      assert (Json.integer (Json.field exclusions "pinned_ticket") = 1);
      assert (Json.integer (Json.field exclusions "unknown_activity") = 1);
      let tight =
        preview (policy (("reserve_bytes", Json.int64 Int64.max_value) :: fields))
      in
      assert (
        Retention_preview.equal_status Insufficient_space (Retention_preview.status tight));
      let disabled = preview Retention_policy.default in
      assert (Retention_preview.equal_status Disabled (Retention_preview.status disabled));
      let summary = Retention_preview.to_json disabled in
      assert (
        not
          (List.is_empty
             (Json.list (Json.field (Json.field summary "history_candidates") "items"))));
      let tiny =
        preview
          (policy
             (("max_bytes", Json.int 1) :: ("reserve_bytes", Json.int64 0L) :: fields))
      in
      assert (Retention_preview.equal_status No_eligible (Retention_preview.status tiny))));
  print_endline
    "oldest eligible cohort, scoped pins, byte limits and disk reserve verified";
  [%expect
    {| oldest eligible cohort, scoped pins, byte limits and disk reserve verified |}]
;;
