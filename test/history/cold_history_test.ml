open Core
open Workgraph

let unwrap = Disk.unwrap

let append store session key input =
  Session_store.append
    store
    ~session
    ~actor:History_test.actor
    ~inputs:[ input ]
    ~key:("agent:" ^ key)
    ~request_hash:(Json.hash key)
    ()
;;

let create store session label =
  let metadata =
    Session.create
      ~workspace:History_test.workspace
      ~id:session
      ~title:label
      ~actor:History_test.actor
      ~scopes:[ Entity_ref.Workspace ]
      ()
    |> unwrap
  in
  Session_store.create
    store
    metadata
    ~key:("agent:create-" ^ label)
    ~request_hash:(Json.hash label)
  |> unwrap
  |> ignore
;;

let event capture session sequence =
  let reference = Session.Event_ref.create ~session ~sequence |> unwrap in
  Session_store.Capture.event capture reference |> unwrap
;;

let read capture ~fs ~root reference =
  Session_store.read_capture_blob capture ~fs ~root reference ~offset:0 ~length:8
  |> Result.map ~f:fst
;;

let search index capture ~include_cold =
  History_index.advance index capture ~include_cold ~max_events:100 () |> unwrap |> ignore;
  History_index.search
    index
    capture
    ~text:"cold needle"
    ~limit:10
    ~max_bytes:4096
    ~include_cold
    ()
;;

let%expect_test
    "cold checkpoint preserves mixed payloads receipts ancestor lookups and portable \
     restore"
  =
  History_test.with_store (fun _env fs parent _ ->
    Eio.Switch.run (fun sw ->
      let root = parent ^ "/workspace"
      and destination = parent ^ "/archive"
      and offline = parent ^ "/offline" in
      Disk.ensure_directory Eio.Path.(fs / destination);
      Store.create
        ~fs
        ~root
        ~workspace:History_test.workspace
        ~name:"History retention"
        ~creation_token:(String.make 64 'a')
      |> unwrap;
      let store, state = Store.open_existing ~sw ~fs ~root |> unwrap in
      let cold = History_test.session in
      let hot = Session_id.of_string "other" |> unwrap in
      let unique_content = String.make (512 * 1024) 'a' in
      let needle = "a cold needle in the transcript" in
      let unique = History_test.input ~text:needle "unique" unique_content in
      let shared = History_test.input "shared" "common payload" in
      let exact =
        Store.with_history store ~f:(fun history ->
          create history cold "cold";
          append history cold "unique" unique)
        |> unwrap
      in
      let before = Store.history_capture store |> unwrap in
      let before_snapshot = Store.capture store ~state |> unwrap in
      let before_head = Session_store.Capture.head before in
      let prior_location =
        Session_store.Capture.blob before (event before cold 1 |> Session_event.payload)
        |> unwrap
      in
      Store.with_history store ~f:(fun history ->
        append history cold "cold-shared" shared |> unwrap |> ignore;
        create history hot "hot";
        append history hot "hot-shared" shared |> unwrap |> ignore;
        for i = 1 to 8 do
          append
            history
            hot
            ("additional-" ^ Int.to_string i)
            (History_test.input ("additional-" ^ Int.to_string i) "more")
          |> unwrap
          |> ignore
        done;
        Session_store.archive
          history
          ~session:cold
          ~key:"agent:archive"
          ~request_hash:(Json.hash "archive"))
      |> unwrap
      |> ignore;
      let full = Store.history_capture store |> unwrap in
      let index = History_index.create ~fs ~root in
      let items result = Json.list (Json.field result "items") |> List.length in
      printf
        "prearchive indexed matches %d\n"
        (search index full ~include_cold:false |> unwrap |> items);
      let sessions = Session_id.Set.singleton cold in
      let estimate = Session_store.Cold.estimate full ~sessions in
      printf
        "copy estimate accounts for payload and source %b\n"
        (estimate.copy_bytes > 2 * String.length unique_content
         && estimate.reclaimable_bytes < estimate.copy_bytes);
      let plan =
        Store.prepare_history_archive
          store
          ~destination
          ~sessions
          ~max_bytes:estimate.copy_bytes
        |> unwrap
        |> Option.value_exn
      in
      let staged = Session_store.Cold.copy plan |> unwrap in
      let archive_blob =
        Eio.Path.(
          fs / destination / "workgraph-history-test" / "blobs" / Json.hash unique_content)
      in
      Disk.replace archive_blob (String.make (String.length unique_content) 'b');
      History_test.show (Store.publish_history_archive store plan staged ~validate:ignore);
      Disk.replace archive_blob unique_content;
      let staged = Session_store.Cold.copy plan |> unwrap in
      let publish ~validate = Store.publish_history_archive store plan staged ~validate in
      let raw = History_test.segment fs root in
      let retired_copy = Eio.Path.(fs / parent / "retired-segment") in
      File_content.copy raw ~dst:retired_copy ~max_bytes:estimate.copy_bytes
      |> unwrap
      |> ignore;
      History_test.show
        (publish ~validate:(fun () -> Json.fail Conflict "eligibility changed"));
      printf "rejected publication retains source %b\n" (Eio.Path.is_file raw);
      let receipt = publish ~validate:ignore |> unwrap in
      let after = Store.history_capture store |> unwrap in
      printf
        "head and sequence are stable %b\n"
        (Option.equal
           String.equal
           (Session_store.Capture.head full)
           (Session_store.Capture.head after)
         && Session_store.Capture.sequence full = Session_store.Capture.sequence after);
      printf
        "hot commits released %d\n"
        (Session_store.Capture.hot_commits full - Session_store.Capture.hot_commits after);
      printf
        "cold extents actually reclaimed %b\n"
        ((not (Eio.Path.is_file raw))
         && Json.integer (Json.field receipt "reclaimed_bytes")
            >= String.length unique_content);
      let hot_read = event after hot 1 |> Session_event.payload in
      let cold_read = event before cold 1 |> Session_event.payload in
      let digest, size =
        File_content.Location.inspect
          prior_location
          ~root:Eio.Path.(fs / root)
          ~max_bytes:(String.length unique_content)
        |> unwrap
      in
      printf
        "prepublication location survives unlink %b\n"
        (String.equal digest cold_read.digest && size = cold_read.size_bytes);
      let hot_search = search index full ~include_cold:false |> unwrap in
      printf
        "cached index excludes cold matches %d and reports omitted sessions %d\n"
        (items hot_search)
        (Json.integer
           (Json.field (Json.field hot_search "cold_coverage") "omitted_sessions"));
      printf
        "explicit cold search matches %d\n"
        (search index full ~include_cold:true |> unwrap |> items);
      let export = parent ^ "/export" in
      Snapshot.write
        before_snapshot
        ~fs
        ~destination:export
        ~stage:(parent ^ "/stage")
        ~check_cancelled:ignore
        ~before_publish:ignore
      |> unwrap
      |> ignore;
      Eio.Path.rename Eio.Path.(fs / destination) Eio.Path.(fs / offline);
      (* Emulate a crash after the catalog sync but before retired source unlink. *)
      Eio.Path.rename retired_copy raw;
      History_test.show (Store.reclaim_history_archive store);
      printf
        "offline interrupted reclamation retains original source %b\n"
        (Eio.Path.is_file raw);
      History_test.show (search index after ~include_cold:true);
      History_test.show (read before ~fs ~root cold_read);
      printf
        "shared active bytes remain local %s\n"
        (read after ~fs ~root hot_read |> unwrap);
      Store.close store;
      let store, state = Store.open_existing ~sw ~fs ~root |> unwrap in
      let reopened = Store.history_capture store |> unwrap in
      let old =
        Session_store.resolve_capture reopened ~fs ~root ~head:before_head |> unwrap
      in
      printf
        "old ancestry available offline %b\n"
        (Session_store.Capture.upper_bound old ~session:cold = 1);
      let retry =
        Store.with_history store ~f:(fun history -> append history cold "unique" unique)
        |> unwrap
      in
      printf
        "archive preserves exact receipt %b\n"
        (String.equal (Json.canonical exact) (Json.canonical retry));
      Eio.Path.rename Eio.Path.(fs / offline) Eio.Path.(fs / destination);
      Store.reclaim_history_archive store |> unwrap;
      Store.reclaim_history_archive store |> unwrap;
      printf
        "reopened maintenance finishes original source reclamation %b\n"
        (not (Eio.Path.is_file raw));
      let verified = Snapshot.verify ~fs ~directory:export |> unwrap in
      let restored = parent ^ "/restored" in
      Snapshot.copy_portable verified ~fs ~destination:restored |> unwrap;
      let restored_store, restored_state =
        Store.open_existing ~sw ~fs ~root:restored |> unwrap
      in
      let snapshot = Store.capture restored_store ~state:restored_state |> unwrap in
      Snapshot.validate_canonical verified ~snapshot |> unwrap;
      let restored_capture = Store.history_capture restored_store |> unwrap in
      printf
        "portable restore retains exact cold bytes %s\n"
        (read restored_capture ~fs ~root:restored cold_read |> unwrap);
      Eio.Path.rename Eio.Path.(fs / destination) Eio.Path.(fs / offline);
      Store.with_history store ~f:(fun history ->
        append history hot "rehydrate" (History_test.input "rehydrate" unique_content))
      |> unwrap
      |> ignore;
      printf
        "active inline append rehydrates offline cold content %s\n"
        (read reopened ~fs ~root cold_read |> unwrap);
      Store.close restored_store;
      Store.close store;
      let reopened, _ = Store.open_existing ~sw ~fs ~root |> unwrap in
      printf
        "rehydrated payload survives restart %s\n"
        (read (Store.history_capture reopened |> unwrap) ~fs ~root cold_read |> unwrap);
      Store.close reopened;
      ignore (state : State.t)));
  [%expect
    {|
    prearchive indexed matches 1
    copy estimate accounts for payload and source true
    Conflict
    Conflict
    rejected publication retains source true
    head and sequence are stable true
    hot commits released 4
    cold extents actually reclaimed true
    prepublication location survives unlink true
    cached index excludes cold matches 0 and reports omitted sessions 1
    explicit cold search matches 1
    Storage_unavailable
    offline interrupted reclamation retains original source true
    Storage_unavailable
    Storage_unavailable
    shared active bytes remain local common p
    old ancestry available offline true
    archive preserves exact receipt true
    reopened maintenance finishes original source reclamation true
    portable restore retains exact cold bytes aaaaaaaa
    active inline append rehydrates offline cold content aaaaaaaa
    rehydrated payload survives restart aaaaaaaa
    |}]
;;
