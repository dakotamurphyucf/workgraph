open Core
open Workgraph

let ok = Disk.unwrap
let workspace = Id.Workspace.of_string "lineage" |> ok

let event revision text =
  Json.obj
    [ "revision", Json.int revision
    ; "actor", Json.string "agent"
    ; "timestamp", Json.string "fixture"
    ; "targets", `Array [ Entity_ref.jsonaf_of_t Workspace ]
    ; "changes", `Array [ `Array [ Json.string "Workspace_updated"; Json.string text ] ]
    ]
;;

let read activity fields =
  Change_feed.read
    ~workspace
    ~revision:(List.length activity)
    ~activity
    ~params:(Json.obj (("workspace_id", Id.Workspace.jsonaf_of_t workspace) :: fields))
;;

let index events =
  List.fold events ~init:Planning_lineage.Index.empty ~f:(fun index event ->
    Planning_lineage.Index.append index ~event |> ok)
;;

let read_indexed index fields =
  Change_feed.read_indexed
    index
    ~workspace
    ~params:(Json.obj (("workspace_id", Id.Workspace.jsonaf_of_t workspace) :: fields))
;;

let report (result : (Jsonaf.t, Problem.t) Result.t) =
  match result with
  | Ok response ->
    Json.field response "items"
    |> Json.list
    |> List.map ~f:(fun item -> Json.field item "revision" |> Json.integer)
    |> fun positions -> print_s [%sexp (positions : int list)]
  | Error error -> print_s [%sexp (error.kind : Problem.kind)]
;;

let%expect_test "completed cursor rejects same-revision and longer replaced branches" =
  let first = event 1 "first" in
  let original = [ event 2 "original"; first ] in
  let cursor = read original [] |> ok |> fun response -> Json.field response "cursor" in
  List.iter
    [ [ event 2 "replacement"; first ]
    ; [ event 3 "later"; event 2 "replacement"; first ]
    ]
    ~f:(fun replaced -> report (read replaced [ "cursor", cursor ]));
  report (read (event 3 "later" :: original) [ "cursor", cursor ]);
  [%expect
    {|
    Conflict
    Conflict
    (3)
    |}]
;;

let%expect_test "partial cursor checks its full bound and empty prefix can advance" =
  let original = [ event 2 "second"; event 1 "first" ] in
  let page = read original [ "limit", Json.int 1 ] |> ok in
  let replaced = [ event 2 "replacement"; event 1 "first" ] in
  report (read replaced [ "cursor", Json.field page "cursor" ]);
  let empty = read [] [] |> ok in
  report (read [ event 1 "first" ] [ "cursor", Json.field empty "cursor" ]);
  [%expect
    {|
    Conflict
    (1)
    |}]
;;

let%expect_test "current cursors require a lineage anchor" =
  let response = read [ event 1 "first" ] [] |> ok in
  let encoded = Json.field response "cursor" |> Json.text in
  let decoded = Base64.decode_exn encoded |> Json.parse |> ok in
  let missing =
    match decoded with
    | `Object fields ->
      Json.obj (List.filter fields ~f:(fun (key, _) -> not (String.equal key "anchor")))
    | _ -> assert false
  in
  let encoded = Json.canonical missing |> Base64.encode_string |> Json.string in
  report (read [ event 1 "first" ] [ "cursor", encoded ]);
  [%expect {| Invalid_argument |}]
;;

let%expect_test "indexed pages retain exact wire cursors, filters and historical bounds" =
  let initial = List.init 5 ~f:(fun i -> event (i + 1) "original") in
  let pinned = index initial in
  let appended = event 6 "later" in
  let current = Planning_lineage.Index.append pinned ~event:appended |> ok in
  let limit =
    [ "limit", Json.int 2; "kinds", `Array [ Json.string "workspace_updated" ] ]
  in
  let assert_compatible index events fields =
    let legacy = read events fields |> ok in
    let indexed = read_indexed index fields |> ok in
    if not (String.equal (Json.canonical legacy) (Json.canonical indexed))
    then failwith "feed response changed";
    report (Ok indexed);
    ("cursor", Json.field indexed "cursor") :: limit
  in
  let first = assert_compatible pinned (List.rev initial) limit in
  let advance = assert_compatible current (appended :: List.rev initial) in
  let second = advance first in
  let terminal = advance second in
  ignore (advance terminal : (string * Jsonaf.t) list);
  report (read_indexed current [ "after", Json.int 6; "actor_id", Json.string "agent" ]);
  let replacement = index (List.take initial 4 @ [ event 5 "different"; appended ]) in
  report (read_indexed replacement first);
  let legacy_range = appended :: List.rev initial in
  let legacy, checkpoint =
    Planning_lineage.with_checkpoint legacy_range ~through:5 ~checkpoint:(Some 2) |> ok
  in
  let indexed, indexed_checkpoint =
    Planning_lineage.Index.with_checkpoint current ~through:5 ~checkpoint:(Some 2) |> ok
  in
  print_s
    [%sexp
      (( Planning_lineage.equal legacy indexed
       , Option.equal String.equal checkpoint indexed_checkpoint )
       : bool * bool)];
  [%expect
    {|
    (1 2)
    (3 4)
    (5)
    (6)
    ()
    Conflict
    (true true)
    |}]
;;

let%expect_test "indexed construction rejects audit gaps and validates capture bounds" =
  let index = index [ event 1 "first" ] in
  let report_problem value =
    match value with
    | Ok _ -> print_endline "unexpected success"
    | Error error -> print_s [%sexp (error.Problem.kind : Problem.kind)]
  in
  report_problem (Planning_lineage.Index.append index ~event:(event 3 "gap"));
  report_problem (Planning_lineage.Index.append index ~event:(event 1 "duplicate"));
  report_problem
    (Planning_lineage.Index.with_checkpoint index ~through:2 ~checkpoint:None);
  report_problem
    (Planning_lineage.Index.with_checkpoint index ~through:1 ~checkpoint:(Some 2));
  report (read_indexed index []);
  [%expect
    {|
    Corrupt_store
    Corrupt_store
    Corrupt_store
    Invalid_argument
    (1)
    |}]
;;
