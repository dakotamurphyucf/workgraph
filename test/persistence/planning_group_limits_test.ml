open Core
open Workgraph
open Group_test

let print_limits limits =
  printf
    "%d/%d/%d\n"
    (Planning_group_limits.max_members limits)
    (Planning_group_limits.max_transaction_bytes limits)
    (Planning_group_limits.max_frame_bytes limits)
;;

let%expect_test "runtime group settings retain defaults and enforce stable ceilings" =
  print_limits Planning_group_limits.default;
  print_limits (Planning_group_limits.create ~max_members:1 ~max_frame_bytes:1 () |> ok);
  List.iter
    [ Planning_group_limits.create ~max_members:0 ()
    ; Planning_group_limits.create ~max_members:1025 ()
    ; Planning_group_limits.create ~max_transaction_bytes:(-1) ()
    ; Planning_group_limits.create ~max_transaction_bytes:67_108_865 ()
    ; Planning_group_limits.create ~max_frame_bytes:0 ()
    ; Planning_group_limits.create ~max_frame_bytes:134_217_729 ()
    ]
    ~f:(fun result -> print_endline (outcome result));
  [%expect
    {|
    64/4194304/33554432
    1/4194304/1
    Invalid_argument
    Invalid_argument
    Invalid_argument
    Invalid_argument
    Invalid_argument
    Invalid_argument
    |}]
;;

let%expect_test
    "raising member count survives recovery, lower budgets spare strict writes"
  =
  with_directory (fun ~sw ~fs ~base ->
    let root = base ^ "/workspace" in
    create ~fs ~root;
    with_store ~sw ~fs ~root (fun store state ->
      let first =
        prepare state (comment "first" "strict works with tiny group targets")
      in
      let group_full limits =
        let group = Store.begin_commit_group ~limits store |> ok in
        match add group "first" first with
        | Error Store.Group_full -> true
        | _ -> false
      in
      printf
        "canonical/group bounds split: %b/%b\n"
        (group_full (Planning_group_limits.create ~max_transaction_bytes:1 () |> ok))
        (group_full (Planning_group_limits.create ~max_frame_bytes:1 () |> ok));
      printf
        "strict singleton: %s\n"
        (outcome
           (Store.commit
              store
              ~prepared:first
              ~key:(key "first")
              ~request_hash:(Json.hash "first")));
      let limits = Planning_group_limits.create ~max_members:70 () |> ok in
      let group, _ =
        List.init 70 ~f:(fun index -> "custom-" ^ Int.to_string index)
        |> List.fold
             ~init:(Store.begin_commit_group ~limits store |> ok, State.candidate first)
             ~f:(fun (group, state) id ->
               let prepared = prepare state (comment id "small") in
               let group, _ = add group id prepared |> require_added in
               group, State.candidate prepared)
      in
      printf "70 members at capacity: %b\n" (Store.commit_group_at_capacity group);
      Store.commit_group store group |> ok);
    with_store ~sw ~fs ~root (fun store state ->
      printf
        "reopened last revision and receipt: %d/%b\n"
        (State.revision state)
        (Option.is_some (Store.lookup_receipt store ~key:(key "custom-69") |> ok))));
  [%expect
    {|
    canonical/group bounds split: true/true
    strict singleton: committed
    70 members at capacity: true
    reopened last revision and receipt: 71/true
    |}]
;;

let%expect_test "raised byte budgets permit a group above the default transaction bytes" =
  with_directory (fun ~sw ~fs ~base ->
    let root = base ^ "/workspace" in
    create ~fs ~root;
    with_store ~sw ~fs ~root (fun store state ->
      let limit = 6 * 1024 * 1024 in
      let limits =
        Planning_group_limits.create
          ~max_transaction_bytes:limit
          ~max_frame_bytes:limit
          ()
        |> ok
      in
      let body = String.make 65_536 '"' in
      let commands prefix =
        Domain_command.Batch
          (List.init 20 ~f:(fun i -> comment (prefix ^ Int.to_string i) body))
      in
      let first = prepare state (commands "a-") in
      let second = prepare (State.candidate first) (commands "b-") in
      let group, _ =
        add (Store.begin_commit_group ~limits store |> ok) "a" first |> require_added
      in
      let group, _ = add group "b" second |> require_added in
      Store.commit_group store group |> ok;
      let sizes =
        match segment_frames (segment ~fs ~root) with
        | [ frame ] -> List.map frame ~f:(fun (_, bytes) -> String.length bytes)
        | _ -> failwith "expected a single durable frame"
      in
      printf
        "group members=%d above default=%b\n"
        (List.length sizes)
        (List.sum (module Int) sizes ~f:Fn.id
         > Planning_group_limits.max_transaction_bytes Planning_group_limits.default));
    with_store ~sw ~fs ~root (fun _store state ->
      printf "reopened revision=%d\n" (State.revision state)));
  [%expect
    {|
    group members=2 above default=true
    reopened revision=2
    |}]
;;

let%expect_test "planning codec accepts a large group while history keeps its bounds" =
  with_directory (fun ~sw:_ ~fs ~base ->
    let path = Eio.Path.(fs / base / "segment") in
    History_segment.create path |> ok;
    let entry kind bytes = { History_segment.kind; digest = Json.hash bytes; bytes } in
    let size = 17 * 1024 * 1024 in
    let entries =
      [ entry Batch "synthetic transaction"
      ; entry Blob (String.make size 'a')
      ; entry Blob (String.make size 'b')
      ]
    in
    let locations, through =
      History_segment.append ~profile:Planning path ~expected_end:0 entries |> ok
    in
    printf "history scan: %s\n" (outcome (History_segment.scan path ~through ~f:ignore));
    let recovered = ref 0 in
    let replayed =
      History_segment.recover ~profile:Planning path ~f:(fun frame ->
        List.iter frame ~f:(fun (_, bytes) ->
          recovered := !recovered + String.length bytes))
      |> ok
    in
    printf "planning recovered: %d/%b\n" !recovered (replayed = through);
    let location = List.last_exn locations in
    Eio.Path.with_open_out path ~create:`Never (fun file ->
      Eio.File.pwrite_all
        file
        ~file_offset:(Optint.Int63.of_int location.offset)
        [ Cstruct.of_string "x" ]);
    printf
      "complete corrupted planning frame: %s\n"
      (outcome (History_segment.recover ~profile:Planning path ~f:ignore)));
  [%expect
    {|
    history scan: Corrupt_store
    planning recovered: 35651605/true
    complete corrupted planning frame: Corrupt_store
    |}]
;;
