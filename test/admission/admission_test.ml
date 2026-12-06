open Core
open Workgraph

let ok = function
  | Ok value -> value
  | Error problem -> failwith problem.Problem.message
;;

let%expect_test "admission decode independently validates ceiling units and arithmetic" =
  let json used maximum remaining unit_ =
    Json.obj
      [ "name", Json.string "active_uploads"
      ; "unit", Json.string unit_
      ; "used", Json.string used
      ; "limit", Json.string maximum
      ; "remaining", Json.string remaining
      ; ( "severity"
        , Json.string
            (if String.equal used "8" || String.equal used "9"
             then "critical"
             else "normal") )
      ; ( "threshold_percent"
        , Json.string
            (if String.equal used "8" || String.equal used "9" then "95" else "0") )
      ; ( "percent_used"
        , Json.string
            (if String.equal used "8" || String.equal used "9"
             then "100"
             else if String.equal used "1"
             then "12"
             else "0") )
      ; "lifetime", Json.string "temporary"
      ]
  in
  List.iter
    [ json "0" "8" "8" "count"
    ; json "8" "8" "0" "count"
    ; json "9" "8" "0" "count"
    ; json "9" "257" "0" "count"
    ; json "1" "9" "8" "count"
    ; json "1" "8" "8" "count"
    ; json "1" "8" "7" "bytes"
    ; json "-1" "8" "9" "count"
    ]
    ~f:(fun json ->
      print_s [%sexp (Result.is_ok (Api_codec.decode Admission.codec json) : bool)]);
  [%expect
    {|
    true
    true
    true
    false
    false
    false
    false
    false
    |}]
;;

let%expect_test "fact tombstones keep admission keys and increase retained bytes" =
  let actor = ok (Id.Actor.of_string "agent") in
  let key = ok (Facts.Key.of_string "answer") in
  let change command state sequence =
    let event, _ =
      ok (Facts.prepare state command ~actor ~run:None ~timestamp:"recorded" ~sequence)
    in
    ok (Facts.apply state event)
  in
  let first =
    change
      (Facts.Command.Put
         { scope = Workspace
         ; key
         ; references = None
         ; expected_revision = 0
         ; value = ok (Facts.Value.of_json (Json.string "hello"))
         })
      Facts.empty
      1
  in
  let deleted =
    change (Delete { scope = Workspace; key; expected_revision = 1 }) first 2
  in
  let used state limit =
    Facts.admission state
    |> List.find_exn ~f:(fun meter -> Admission.Limit.equal (Admission.limit meter) limit)
    |> Admission.used
  in
  print_s
    [%sexp
      ((used Facts.empty Fact_keys, used first Fact_keys, used deleted Fact_keys)
       : int * int * int)];
  print_s
    [%sexp
      (used Facts.empty Fact_version_bytes < used first Fact_version_bytes
       && used first Fact_version_bytes < used deleted Fact_version_bytes
       : bool)];
  [%expect
    {|
    (0 1 1)
    true
    |}]
;;

let%expect_test "lowered quotas preserve exact usage and replay safety independently" =
  let profile =
    Admission.Profile.set Admission.Profile.default History_commits ~maximum:2 |> ok
  in
  let wire = Api_codec.encode Admission.Profile.codec profile |> ok in
  let profile = Api_codec.decode Admission.Profile.codec wire |> ok in
  let meter = Admission.create ~profile History_commits ~used:4 |> ok in
  let readback =
    Api_codec.encode Admission.codec meter |> ok |> Api_codec.decode Admission.codec |> ok
  in
  print_s
    [%sexp
      (Admission.equal meter readback : bool)
    , (Admission.used meter : int)
    , (Admission.maximum meter : int)
    , (Admission.remaining meter : int)
    , (Admission.percent_used meter : int)];
  let check ?replay attempted =
    Admission.check ?replay profile History_commits ~used:4 ~attempted ~kind:Blocked
  in
  print_s
    [%sexp
      (List.map
         [ check 3
         ; check 4
         ; check 5
         ; check ~replay:true 5
         ; check ~replay:true 10_000_001
         ]
         ~f:Result.is_ok
       : bool list)];
  let session_limit = Admission.Profile.limit profile Session_sequence in
  print_s [%sexp (session_limit : int)];
  [%expect
    {|
    (true 4 2 0 100)
    (true true false true false)
    1000000
    |}]
;;

let%expect_test "health orders large configured quotas with exact ratios" =
  let set profile limit maximum = Admission.Profile.set profile limit ~maximum |> ok in
  let profile =
    set Admission.Profile.default Planning_payload_bytes 8_000_000_000
    |> fun profile -> set profile Planning_transaction_bytes 8_000_000_000
  in
  let meters =
    List.map Admission.Limit.all ~f:(fun limit ->
      let used =
        match limit with
        | Planning_payload_bytes -> 7_000_000_000
        | Planning_transaction_bytes -> 5_000_000_000
        | _ -> 0
      in
      Admission.create ~profile limit ~used |> ok)
  in
  let summary = Admission.Summary.create meters |> ok in
  let decoded =
    Api_codec.encode Admission.Summary.codec summary
    |> ok
    |> Api_codec.decode Admission.Summary.codec
    |> ok
  in
  List.iter (Admission.Summary.meters decoded) ~f:(fun meter ->
    printf
      "%s %d%%\n"
      (Admission.Limit.name (Admission.limit meter))
      (Admission.percent_used meter));
  [%expect
    {|
    planning_payload_bytes 87%
    planning_transaction_bytes 62%
    planning_commits 0%
    |}]
;;

let%expect_test "wire and durable positions accept values above the default quota" =
  let workspace = Id.Workspace.of_string "workspace" |> ok in
  let session = Session_id.of_string "session" |> ok in
  List.iter [ 1_000_001; 10_000_000; 10_000_001 ] ~f:(fun sequence ->
    let api_history = Api_position.History_sequence.of_int sequence in
    let api_session = Api_position.Session_sequence.of_int sequence in
    let durable_head =
      History_storage.Head.create ~workspace ~sequence ~digest:(Some (String.make 64 '0'))
    in
    let event_ref = Session.Event_ref.create ~session ~sequence in
    print_s
      [%sexp
        (sequence : int)
      , (Result.is_ok api_history : bool)
      , (Result.is_ok api_session : bool)
      , (Result.is_ok durable_head : bool)
      , (Result.is_ok event_ref : bool)]);
  [%expect
    {|
    (1000001 true true true true)
    (10000000 true true true true)
    (10000001 false false false false)
    |}]
;;
