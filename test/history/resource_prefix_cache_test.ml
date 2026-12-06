open Core
open Workgraph
module Cache = Resource_prefix_cache

let%expect_test "resource prefixes have bounded byte and entry retention" =
  History_test.with_store (fun _env fs root _store ->
    let source = Eio.Path.(fs / root / "stamp") in
    Disk.write_new source "stamp";
    let stamp = Cache.Stamp.read source in
    let cache = Cache.create () in
    let max_bytes = 65_536 in
    let digest n = Json.hash (Int.to_string n) in
    let find ?(source = Cache.Packed) ?(max_bytes = max_bytes) n =
      match Cache.find cache ~source ~digest:(digest n) ~max_bytes ~stamp with
      | Current _ -> true
      | Miss | Changed _ -> false
    in
    let add n prefix =
      Cache.add cache ~source:Packed ~digest:(digest n) ~max_bytes ~stamp prefix
    in
    let full =
      Cache.Prefix.create ~bytes:(String.make max_bytes 'x') ~total_bytes:max_bytes
    in
    for n = 0 to 31 do
      add n full
    done;
    printf "oldest before pressure: %b\n" (find 0);
    add 32 full;
    printf "recently used: %b, next oldest: %b\n" (find 0) (find 1);
    printf
      "shorter budget: %b, loose location: %b\n"
      (find ~max_bytes:65535 0)
      (find ~source:Loose 0);
    Cache.clear cache;
    let empty = Cache.Prefix.create ~bytes:"" ~total_bytes:0 in
    for n = 0 to 128 do
      add n empty
    done;
    printf "empty oldest: %b, empty newest: %b\n" (find 0) (find 128));
  [%expect
    {|
    oldest before pressure: true
    recently used: true, next oldest: false
    shorter budget: false, loose location: false
    empty oldest: false, empty newest: true
    |}]
;;

let%expect_test "cached trigrams only reject impossible resource matches" =
  let module Text = Search.Text in
  let id = Id.Resource.of_string "text" |> Disk.unwrap in
  let text =
    String.concat (List.init 32 ~f:(fun _ -> "A small caFé 🙂 with mixed CASE. "))
  in
  let entry text =
    let outcome = Text.Content { text; total_bytes = String.length text } in
    { Text.Capture.id
    ; version = 1
    ; digest = Json.hash text
    ; indexed_outcome = Text.Indexed_outcome.create outcome
    }
  in
  let singleton = Text.Capture.of_indexed_texts [ entry text ] in
  List.iter [ 3; 5; 11 ] ~f:(fun len ->
    for pos = 0 to String.length text - len do
      let query = String.uppercase (String.sub text ~pos ~len) in
      assert (Text.Capture.may_match singleton ~text:query id)
    done);
  printf
    "short needle uses exact matcher: %b\n"
    (Text.Capture.may_match singleton ~text:"qq" id);
  printf
    "absent trigrams removed: %b\n"
    (not (Text.Capture.may_match singleton ~text:"qzvn" id));
  let duplicates = Text.Capture.of_indexed_texts [ entry text; entry "qzvn" ] in
  printf
    "duplicate source inputs use exact matcher: %b\n"
    (Text.Capture.may_match duplicates ~text:"qzvn" id);
  [%expect
    {|
    short needle uses exact matcher: true
    absent trigrams removed: true
    duplicate source inputs use exact matcher: true
    |}]
;;

let%expect_test "search domains can fill the same cold prefix filter" =
  let module Text = Search.Text in
  let id = Id.Resource.of_string "shared" |> Disk.unwrap in
  let text = String.make 65_000 'x' ^ "Needle for both domains" in
  let outcome = Text.Content { text; total_bytes = String.length text } in
  let entry =
    { Text.Capture.id
    ; version = 1
    ; digest = Json.hash text
    ; indexed_outcome = Text.Indexed_outcome.create outcome
    }
  in
  let matching_capture = Text.Capture.of_indexed_texts [ entry ] in
  let missing_capture = Text.Capture.of_indexed_texts [ entry ] in
  Eio_main.run (fun env ->
    Eio.Switch.run (fun sw ->
      let pool =
        Eio.Executor_pool.create ~sw ~domain_count:2 (Eio.Stdenv.domain_mgr env)
      in
      let start, release = Eio.Promise.create () in
      let launch capture text =
        let ready, notify = Eio.Promise.create () in
        let result =
          Eio.Fiber.fork_promise ~sw (fun () ->
            Eio.Executor_pool.submit_exn pool ~weight:1. (fun () ->
              Eio.Promise.resolve notify ();
              Eio.Promise.await start;
              Text.Capture.may_match capture ~text id))
        in
        ready, result
      in
      let matching_ready, matching = launch matching_capture "NEEDLE" in
      let missing_ready, missing = launch missing_capture "qzvn" in
      Eio.Promise.await matching_ready;
      Eio.Promise.await missing_ready;
      Eio.Promise.resolve release ();
      printf "matching candidate: %b\n" (Eio.Promise.await_exn matching);
      printf "missing candidate: %b\n" (Eio.Promise.await_exn missing)));
  [%expect
    {|
    matching candidate: true
    missing candidate: false
    |}]
;;
