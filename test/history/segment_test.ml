open Core
open Workgraph

let unwrap = Disk.unwrap
let show = History_test.show
let item kind bytes : History_segment.entry = { kind; bytes; digest = Json.hash bytes }

let with_segment f =
  History_test.with_store (fun _env fs root _store ->
    let path = Eio.Path.(fs / root / "segment.wgs") in
    History_segment.create path |> unwrap;
    f path)
;;

let resize path length =
  Eio.Path.with_open_out path ~create:`Never (fun file ->
    Eio.File.truncate file (Optint.Int63.of_int length))
;;

let label = function
  | History_segment.Batch -> "batch"
  | History_segment.Blob -> "blob"
;;

let show_group entries =
  List.map entries ~f:(fun ((location : History_segment.location), bytes) ->
    label location.kind, bytes)
  |> [%sexp_of: (string * string) list]
  |> print_s
;;

let%expect_test "read-only scan pins whole frames and streams immutable extents" =
  with_segment (fun path ->
    let identity = History_segment.identify path |> unwrap in
    let binary = "\000\255payload" in
    let locations, first_end =
      History_segment.append
        ~identity
        path
        ~expected_end:0
        [ item Batch "first"; item Blob binary; item Blob "" ]
      |> unwrap
    in
    let _, second_end =
      History_segment.append
        ~identity
        path
        ~expected_end:first_end
        [ item Batch "second" ]
      |> unwrap
    in
    History_segment.scan ~identity path ~through:first_end ~f:show_group |> unwrap;
    [%expect {| ((batch first) (blob "\000\255payload") (blob "")) |}];
    History_segment.scan ~identity path ~through:(first_end + 1) ~f:ignore |> show;
    History_segment.check_end ~identity path ~expected_end:first_end |> show;
    History_segment.check_end ~identity path ~expected_end:second_end |> show;
    let located = List.nth_exn locations 1 in
    let payload = Buffer.create 32 in
    History_segment.inspect ~identity path located ~f:(fun offset chunk ->
      assert (offset = Buffer.length payload);
      Buffer.add_string payload (Cstruct.to_string chunk))
    |> unwrap;
    printf "extent preserved=%b\n" (String.equal binary (Buffer.contents payload));
    History_segment.scan ~identity path ~through:second_end ~f:show_group |> unwrap);
  [%expect
    {|
    Corrupt_store
    Conflict
    ok
    extent preserved=true
    ((batch first) (blob "\000\255payload") (blob ""))
    ((batch second))
    |}]
;;

let%expect_test "recovery trims a short group and permits exact reappend" =
  with_segment (fun path ->
    let _, first_end =
      History_segment.append path ~expected_end:0 [ item Batch "first" ] |> unwrap
    in
    let second = [ item Batch "next decision"; item Blob "large payload" ] in
    let locations, second_end =
      History_segment.append path ~expected_end:first_end second |> unwrap
    in
    let blob = List.last_exn locations in
    resize path (blob.offset + 1);
    History_segment.scan path ~through:first_end ~f:show_group |> unwrap;
    let recovered_end = History_segment.recover path ~f:show_group |> unwrap in
    printf "truncated to verified end=%b\n" (recovered_end = first_end);
    History_segment.check_end path ~expected_end:first_end |> show;
    let appended, new_end =
      History_segment.append path ~expected_end:recovered_end second |> unwrap
    in
    printf
      "same frame extents=%b\n"
      (new_end = second_end
       && List.equal History_segment.equal_location locations appended);
    let recovered_end = History_segment.recover path ~f:show_group |> unwrap in
    printf "complete frame retained=%b\n" (recovered_end = second_end));
  [%expect
    {|
    ((batch first))
    ((batch first))
    truncated to verified end=true
    ok
    same frame extents=true
    ((batch first))
    ((batch "next decision") (blob "large payload"))
    complete frame retained=true
    |}]
;;

let%expect_test "complete corrupt frames and externally replaced segments are refused" =
  with_segment (fun path ->
    let identity = History_segment.identify path |> unwrap in
    let _, first_end =
      History_segment.append ~identity path ~expected_end:0 [ item Batch "first" ]
      |> unwrap
    in
    let locations, second_end =
      History_segment.append
        ~identity
        path
        ~expected_end:first_end
        [ item Batch "second" ]
      |> unwrap
    in
    let location = List.hd_exn locations in
    Eio.Path.with_open_out path ~create:`Never (fun file ->
      Eio.File.pwrite_all
        file
        ~file_offset:(Optint.Int63.of_int location.offset)
        [ Cstruct.of_string "!" ]);
    History_segment.recover ~identity path ~f:show_group |> show;
    History_segment.inspect ~identity path location ~f:(fun _ _ -> ()) |> show;
    History_segment.check_end ~identity path ~expected_end:second_end |> show;
    let parent, _ = Eio.Path.split path |> Option.value_exn in
    let replacement = Eio.Path.(parent / "another-segment") in
    Eio.Path.save replacement (String.make second_end '\000') ~create:(`Exclusive 0o600);
    Eio.Path.rename replacement path;
    History_segment.check_end ~identity path ~expected_end:second_end |> show;
    History_segment.append ~identity path ~expected_end:second_end [ item Batch "third" ]
    |> show;
    History_segment.check_end path ~expected_end:second_end |> show);
  [%expect
    {|
    ((batch first))
    Corrupt_store
    Corrupt_store
    ok
    Conflict
    Conflict
    ok
    |}]
;;

let%expect_test "invalid inputs leave the journal untouched" =
  with_segment (fun path ->
    let batch = item Batch "batch" in
    History_segment.append
      path
      ~expected_end:0
      [ { batch with digest = Json.hash "other" } ]
    |> show;
    History_segment.append path ~expected_end:0 [ batch; batch ] |> show;
    History_segment.append path ~expected_end:0 [ item Blob "blob" ] |> show;
    History_segment.check_end path ~expected_end:0 |> show);
  [%expect
    {|
    Invalid_argument
    Invalid_argument
    Invalid_argument
    ok
    |}]
;;

let%expect_test "positional offsets exceed four GiB without reading the preceding segment"
  =
  with_segment (fun path ->
    let sparse_end = (4 * 1024 * 1024 * 1024) + 64 in
    resize path sparse_end;
    let locations, new_end =
      History_segment.append path ~expected_end:sparse_end [ item Batch "batch" ]
      |> unwrap
    in
    let location = List.hd_exn locations in
    printf "large offset=%b\n" (location.offset > sparse_end && new_end > location.offset);
    History_segment.inspect path location ~f:(fun _ chunk ->
      print_endline (Cstruct.to_string chunk))
    |> unwrap);
  [%expect
    {|
    large offset=true
    batch
    |}]
;;
