open Core
open Workgraph

let unwrap = Disk.unwrap

let%expect_test
    "captured extents are logical ranges and survive growth of the containing file"
  =
  History_test.with_store (fun _env fs root _store ->
    let root = Eio.Path.(fs / root) in
    let source = Eio.Path.(root / "packed") in
    let prefix = "before extent" in
    let boundary = 256 * 1024 in
    let text = String.make (boundary - 2) 'x' ^ "🧪 marker\n" in
    let size = String.length text in
    Disk.write_new source (prefix ^ text ^ "next extent");
    let location =
      File_content.Location.extent
        ~relative:"packed"
        ~offset:(String.length prefix)
        ~length:size
      |> unwrap
    in
    let offsets = ref [] in
    let digest, bytes =
      File_content.Location.inspect_chunks
        location
        ~root
        ~max_bytes:size
        ~f:(fun offset chunk ->
          offsets := (offset, Cstruct.length chunk) :: !offsets;
          if offset = 0
          then
            Eio.Path.with_open_out ~append:true ~create:`Never source (fun file ->
              Eio.Flow.copy_string "journal grew" file))
      |> unwrap
    in
    print_s [%sexp (List.rev !offsets : (int * int) list)];
    printf
      "exact digest and extent size=%b\n"
      (String.equal digest (Json.hash text) && bytes = size);
    let offset = boundary - 4 in
    let length = 9 in
    let hash, total, sliced =
      File_content.Location.inspect_range
        location
        ~root
        ~max_bytes:size
        ~expected_size:size
        ~offset
        ~length
      |> unwrap
    in
    printf
      "verified range crosses chunk boundary=%b\n"
      (String.equal hash digest
       && total = size
       && String.equal sliced (String.sub text ~pos:offset ~len:length));
    printf
      "UTF-8 verification crosses chunk boundary=%b\n"
      (Tuple2.equal
         ~eq1:String.equal
         ~eq2:Int.equal
         (History_text.inspect_location location ~root |> unwrap)
         (digest, size));
    let destination = Eio.Path.(root / "copied") in
    let copied =
      File_content.Location.copy location ~root ~max_bytes:size ~dst:destination |> unwrap
    in
    printf
      "portable copy materializes extent only=%b\n"
      (Tuple2.equal ~eq1:String.equal ~eq2:Int.equal copied (digest, size)
       && String.equal (Disk.read destination) text);
    let incomplete_text =
      File_content.Location.extent
        ~relative:"packed"
        ~offset:(String.length prefix)
        ~length:boundary
      |> unwrap
    in
    History_test.show (History_text.inspect_location incomplete_text ~root);
    Disk.replace source (prefix ^ String.prefix text (size - 1));
    History_test.show (File_content.Location.inspect location ~root ~max_bytes:size);
    History_test.show
      (File_content.Location.extent ~relative:"packed" ~offset:Int.max_value ~length:1);
    History_test.show (File_content.Location.loose ~relative:"../packed"));
  [%expect
    {|
    ((0 262144) (262144 10))
    exact digest and extent size=true
    verified range crosses chunk boundary=true
    UTF-8 verification crosses chunk boundary=true
    portable copy materializes extent only=true
    Invalid_argument
    Corrupt_store
    Invalid_argument
    Invalid_argument
    |}]
;;
