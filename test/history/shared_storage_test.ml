open Core
open Workgraph

let unwrap = Disk.unwrap

let durable receipt =
  match Json.field receipt "durable" with
  | `True -> true
  | `False -> false
  | _ -> failwith "invalid durability indicator"
;;

let publish store state key command =
  let prepared =
    State.prepare state command ~actor:History_test.actor ~timestamp:"fixture" |> unwrap
  in
  Store.commit store ~prepared ~key:("agent:" ^ key) ~request_hash:(Json.hash key)
  |> unwrap
  |> ignore;
  State.candidate prepared
;;

let put_text ~expected_revision text =
  Domain_command.decode
    ~method_:"resource.put_text"
    ~params:
      (Json.obj
         [ "resource_id", Json.string "native-text"
         ; "expected_revision", Json.int expected_revision
         ; "title", Json.string "Native text"
         ; "text", Json.string text
         ])
  |> unwrap
;;

let%expect_test
    "a parked export and an older replay retain both captured journal prefixes"
  =
  History_test.with_store (fun env fs directory _history ->
    Eio.Switch.run (fun sw ->
      let root = directory ^ "/workspace" in
      let path relative = Eio.Path.(fs / root / relative) in
      Store.create
        ~fs
        ~root
        ~workspace:History_test.workspace
        ~name:"Shared storage"
        ~creation_token:(String.make 64 'a')
      |> unwrap;
      let store, empty = Store.open_existing ~sw ~fs ~root |> unwrap in
      Exn.protect
        ~finally:(fun () -> Store.close store)
        ~f:(fun () ->
          let large = String.make (2 * 1024 * 1024) 'p' ^ "history-native tail" in
          let large_size = String.length large in
          let large_digest = Json.hash large in
          let append key input =
            Store.with_history store ~f:(fun history ->
              History_test.append history ~key [ input ])
            |> unwrap
            |> ignore
          in
          Store.with_history store ~f:(fun history -> Ok (History_test.create history))
          |> unwrap
          |> ignore;
          append "large" (History_test.input "large" large);
          let loose = path ("blobs/" ^ large_digest) in
          (match Eio.Path.kind ~follow:false loose with
           | `Not_found -> print_endline "large history bytes begin in the journal"
           | _ -> failwith "history unexpectedly materialized a loose blob");
          let adopted =
            Domain_command.Resource_publish
              { id = Id.Resource.of_string "adopted" |> unwrap
              ; expected_revision = 0
              ; title = "Adopted native binary"
              ; filename = "payload.bin"
              ; mime_type = "application/octet-stream"
              ; digest = large_digest
              ; size_bytes = large_size
              }
          in
          let one = publish store empty "adopt" adopted in
          let offset = large_size - 24 in
          let chunk, size =
            Store.read_blob_range store ~digest:large_digest ~offset ~length:24 |> unwrap
          in
          printf
            "planning verifies the adopted range=%b\n"
            (size = large_size && String.equal chunk (String.suffix large 24));
          let earlier_text = "planning bytes visible at capture\n" in
          let older =
            publish store one "old-text" (put_text ~expected_revision:0 earlier_text)
          in
          let capture = Store.capture store ~state:older |> unwrap in
          let history_head = Snapshot.history_head capture in
          let write snapshot name ~check_cancelled =
            Snapshot.write
              snapshot
              ~fs
              ~stage:(directory ^ "/" ^ name ^ ".stage")
              ~destination:(directory ^ "/" ^ name)
              ~check_cancelled
              ~before_publish:ignore
            |> unwrap
          in
          let parked, park = Eio.Promise.create () in
          let resumed, resume = Eio.Promise.create () in
          let exported, export = Eio.Promise.create () in
          Eio.Fiber.fork ~sw (fun () ->
            Eio.Domain_manager.run (Eio.Stdenv.domain_mgr env) (fun () ->
              let check_cancelled () =
                if not (Eio.Promise.is_resolved parked)
                then (
                  Eio.Promise.resolve park ();
                  Eio.Promise.await resumed)
              in
              Eio.Promise.resolve export (write capture "parked" ~check_cancelled)));
          Eio.Promise.await parked;
          let later_text = "later planning journal bytes" in
          let later_history = "later history journal bytes" in
          Exn.protect
            ~finally:(fun () -> Eio.Promise.resolve resume ())
            ~f:(fun () ->
              ignore
                (publish store older "new-text" (put_text ~expected_revision:1 later_text)
                 : State.t);
              append "later" (History_test.input "later" later_history));
          let manifest = Eio.Promise.await exported in
          let rebuilt =
            Store.capture_at_history store ~revision:(State.revision older) ~history_head
            |> unwrap
          in
          let replayed_manifest = write rebuilt "replayed" ~check_cancelled:ignore in
          let files = Json.field manifest "files" in
          let present bytes =
            Option.is_some (Json.optional files ("portable/blobs/" ^ Json.hash bytes))
          in
          printf
            "original capture exports only its committed blobs=%b\n"
            (present large
             && present earlier_text
             && not (present later_text || present later_history));
          printf
            "older replay has the same complete manifest=%b\n"
            (String.equal (Json.canonical manifest) (Json.canonical replayed_manifest));
          let portable = Eio.Path.(fs / directory / "parked" / "portable" / "blobs") in
          printf
            "large export preserves exact shared bytes=%b\n"
            (String.equal (Disk.read Eio.Path.(portable / large_digest)) large))));
  [%expect
    {|
    large history bytes begin in the journal
    planning verifies the adopted range=true
    original capture exports only its committed blobs=true
    older replay has the same complete manifest=true
    large export preserves exact shared bytes=true
    |}]
;;

let%expect_test "oversized planning adoption is recoverable as a loose verified reference"
  =
  History_test.with_store (fun _env fs directory _history ->
    Eio.Switch.run (fun sw ->
      let root = directory ^ "/workspace" in
      let path relative = Eio.Path.(fs / root / relative) in
      Store.create
        ~fs
        ~root
        ~workspace:History_test.workspace
        ~name:"Shared overflow"
        ~creation_token:(String.make 64 'b')
      |> unwrap;
      let payload = String.make History_segment.maximum_group_bytes 'p' in
      let size_bytes = String.length payload in
      let digest = Json.hash payload in
      let packed = "planning-fixture" in
      Disk.write_new (path packed) ("prefix" ^ payload ^ "suffix");
      let source =
        File_content.Location.extent ~relative:packed ~offset:6 ~length:size_bytes
        |> unwrap
      in
      let history =
        Session_store.open_with_planning_blob_lookup
          ~fs
          ~root
          ~workspace:History_test.workspace
          ~planning_blob_location:(fun ~digest:requested ->
            Option.some_if (String.equal requested digest) source)
        |> unwrap
      in
      ignore (History_test.create history : Jsonaf.t);
      let segment = History_test.segment fs root in
      let prefix = History_test.file_size segment in
      let blob = Session_event.Blob_ref.create ~digest ~size_bytes |> unwrap in
      let event =
        Loose_blob_fixture.input ~payload:(Session_event.Content.Blob blob) "overflow"
      in
      let append history =
        Session_store.buffer_append
          history
          ~session:History_test.session
          ~actor:History_test.actor
          ~inputs:[ event ]
          ~key:"agent:overflow"
          ~request_hash:(Json.hash "overflow")
          ~available_bytes:8192
          ()
        |> unwrap
      in
      let pending = append history in
      printf
        "admission retains the reference without claiming durability=%b\n"
        (Session_store.buffered_bytes history < 8192 && not (durable pending));
      let plan =
        Session_store.start_buffered_flush history () |> unwrap |> Option.value_exn
      in
      ignore (Session_store.Buffered_flush.persist plan |> unwrap : _);
      let loose = path ("blobs/" ^ digest) in
      let identical file =
        let actual, size = File_content.inspect file ~max_bytes:size_bytes |> unwrap in
        String.equal actual digest && size = size_bytes
      in
      printf
        "overflow copies a verified loose blob and bounds the new frame=%b\n"
        (identical loose && History_test.file_size segment - prefix < 8192);
      (* Simulate loss of a short unacknowledged frame after the overflow copy
         became durable. The detached result was never applied by the owner. *)
      Eio.Path.with_open_out ~create:`Never segment (fun file ->
        Eio.File.truncate file (Optint.Int63.of_int (prefix + 16));
        Eio.File.sync file);
      Eio.Path.unlink (path packed);
      let reopened =
        Session_store.open_existing ~fs ~root ~workspace:History_test.workspace |> unwrap
      in
      printf
        "torn frame rolls back while the loose bytes survive=%b\n"
        (History_test.file_size segment = prefix
         && History_test.count (History_test.current reopened) = 0
         && identical loose);
      ignore (append reopened : Jsonaf.t);
      ignore (Session_store.flush_buffered reopened () |> unwrap : bool);
      let receipt = append reopened in
      let store, state = Store.open_existing ~sw ~fs ~root |> unwrap in
      Exn.protect
        ~finally:(fun () -> Store.close store)
        ~f:(fun () ->
          let history = Store.history_capture store |> unwrap in
          printf
            "retry and reopen need only the history files=%b\n"
            (durable receipt && History_test.count history = 1);
          let destination = directory ^ "/portable-export" in
          ignore (Store.export store ~state ~destination |> unwrap : Jsonaf.t);
          ignore
            (Snapshot.verify ~fs ~directory:destination |> unwrap : Snapshot.Verified.t);
          printf
            "portable export preserves the adopted bytes=%b\n"
            (identical Eio.Path.(fs / destination / "portable/blobs" / digest)))));
  [%expect
    {|
    admission retains the reference without claiming durability=true
    overflow copies a verified loose blob and bounds the new frame=true
    torn frame rolls back while the loose bytes survive=true
    retry and reopen need only the history files=true
    portable export preserves the adopted bytes=true
    |}]
;;
