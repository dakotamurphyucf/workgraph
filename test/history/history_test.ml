open Core
open Workgraph

let workspace = Id.Workspace.of_string "history-test" |> Disk.unwrap
let actor = Id.Actor.of_string "agent" |> Disk.unwrap
let session = Session_id.of_string "conversation" |> Disk.unwrap
let hash text = Json.hash text

let show = function
  | Ok _ -> print_endline "ok"
  | Error problem -> print_s [%sexp (problem.Problem.kind : Problem.kind)]
;;

let with_store f =
  Eio_main.run (fun env ->
    let fs = Eio.Stdenv.fs env in
    let nonce = Cstruct.create 16 in
    Eio.Flow.read_exact (Eio.Stdenv.secure_random env) nonce;
    let root = "/tmp/workgraph-history-" ^ Json.hash (Cstruct.to_string nonce) in
    Eio.Path.mkdir ~perm:0o700 Eio.Path.(fs / root);
    Disk.ensure_directory Eio.Path.(fs / root / "blobs");
    let store = Session_store.open_existing ~fs ~root ~workspace |> Disk.unwrap in
    Exn.protect
      ~f:(fun () -> f env fs root store)
      ~finally:(fun () -> Eio.Path.rmtree Eio.Path.(fs / root)))
;;

let create store =
  let metadata =
    Session.create
      ~workspace
      ~id:session
      ~title:"Conversation"
      ~actor
      ~scopes:[ Entity_ref.Workspace ]
      ()
    |> Disk.unwrap
  in
  Session_store.create store metadata ~key:"agent:create" ~request_hash:(hash "create")
  |> Disk.unwrap
;;

let input ?text id payload =
  Session_event.Input.create
    ~client_id:id
    ~role:"tool"
    ~kind:"tool_result"
    ~phase:"completed"
    ~correlation:"call-1"
    ~payload:(Session_event.Content.Inline payload)
    ?searchable_text:(Option.map text ~f:(fun text -> Session_event.Content.Inline text))
    ~attachments:[]
    ()
  |> Disk.unwrap
;;

let append store ~key inputs =
  Session_store.append
    store
    ~session
    ~actor
    ~inputs
    ~key:("agent:" ^ key)
    ~request_hash:(hash key)
    ()
;;

let current store = Session_store.capture store |> Disk.unwrap
let ref_ sequence = Session.Event_ref.create ~session ~sequence |> Disk.unwrap
let count capture = Session_store.Capture.upper_bound capture ~session
let segment fs root = Eio.Path.(fs / root / "history/journal.v1.wgs")

let rotated_segment fs root number =
  Eio.Path.(fs / root / sprintf "history/journal.v1.%06d.wgs" number)
;;

let marker fs root = Eio.Path.(fs / root / "history/journal.v1.json")

let file_size path =
  Eio.Path.with_open_in path (fun file -> Eio.File.size file |> Optint.Int63.to_int)
;;

let write_at path offset bytes =
  Eio.Path.with_open_out ~create:`Never path (fun file ->
    Eio.File.pwrite_all
      file
      ~file_offset:(Optint.Int63.of_int offset)
      [ Cstruct.of_string bytes ];
    Eio.File.sync file)
;;

let segment_append path objects =
  History_segment.append path ~expected_end:(file_size path) objects
  |> Disk.unwrap
  |> ignore
;;

let batch_object json =
  let bytes = Json.canonical json in
  { History_segment.kind = Batch; digest = hash bytes; bytes }
;;

let blob_object bytes = { History_segment.kind = Blob; digest = hash bytes; bytes }

let captured_batch capture ~fs ~root =
  let digest = Session_store.Capture.head capture |> Option.value_exn in
  let location =
    Session_store.Capture.portable_file
      capture
      ~relative:("history/batches/" ^ digest ^ ".json")
    |> Disk.unwrap
  in
  let bytes = Buffer.create 4096 in
  let actual, _ =
    File_content.Location.inspect_chunks
      location
      ~root:Eio.Path.(fs / root)
      ~max_bytes:(4 * 1024 * 1024)
      ~f:(fun _ cstruct -> Buffer.add_string bytes (Cstruct.to_string cstruct))
    |> Disk.unwrap
  in
  assert (String.equal actual digest);
  Json.parse (Buffer.contents bytes) |> Disk.unwrap
;;

let%expect_test "rotation preserves pinned reads, exact receipts and sealed boundaries" =
  with_store (fun _env fs root _store ->
    let reopen () =
      Session_store.For_testing.open_existing ~segment_limit_bytes:1 ~fs ~root ~workspace
    in
    let store = reopen () |> Disk.unwrap in
    ignore (create store : Jsonaf.t);
    let base = segment fs root in
    let base_end = file_size base in
    let first_file = rotated_segment fs root 1 in
    History_segment.create first_file |> Disk.unwrap;
    let store = reopen () |> Disk.unwrap in
    printf "empty prepared successor reopened through=%d\n" (current store |> count);
    let base_head = Session_store.Capture.head (current store) |> Option.value_exn in
    let marker = marker fs root in
    let fields =
      match Json.parse (Disk.read marker) |> Disk.unwrap with
      | `Object fields -> fields
      | _ -> failwith "expected a segment marker object"
    in
    let authorize head =
      let seal = Json.obj [ "head", Json.string head; "length", Json.int base_end ] in
      Disk.replace
        marker
        (Json.canonical (Json.obj (("sealed_segments", `Array [ seal ]) :: fields)))
    in
    authorize (hash "wrong sealed head");
    show (reopen ());
    authorize base_head;
    let store = reopen () |> Disk.unwrap in
    printf "empty authorized segment reopened through=%d\n" (current store |> count);
    let first = input "first" "old" in
    ignore (append store ~key:"first" [ first ] |> Disk.unwrap : Jsonaf.t);
    let pinned = current store in
    let second = input "second" "new" in
    let pending =
      Session_store.buffer_append
        store
        ~session
        ~actor
        ~inputs:[ second ]
        ~key:"agent:second"
        ~request_hash:(hash "second")
        ~available_bytes:Int.max_value
        ()
      |> Disk.unwrap
    in
    printf
      "second append pending=%b\n"
      (String.equal "false" (Json.canonical (Json.field pending "durable")));
    let plan =
      Session_store.start_buffered_flush store () |> Disk.unwrap |> Option.value_exn
    in
    let persisted = Session_store.Buffered_flush.persist plan in
    printf "still published through=%d\n" (current store |> count);
    let read capture sequence =
      let event = Session_store.Capture.event capture (ref_ sequence) |> Disk.unwrap in
      Session_store.read_capture_blob
        capture
        ~fs
        ~root
        (Session_event.payload event)
        ~offset:0
        ~length:3
      |> Disk.unwrap
      |> fst
    in
    printf "pinned payload on sealed segment=%s\n" (read pinned 1);
    ignore
      (Session_store.finish_buffered_flush store plan persisted |> Disk.unwrap : bool);
    let active = rotated_segment fs root 2 in
    let active_end = file_size active in
    write_at active active_end "short";
    let store = reopen () |> Disk.unwrap in
    let capture = current store in
    printf
      "recovered through=%d payloads=%s/%s repaired=%b\n"
      (count capture)
      (read capture 1)
      (read capture 2)
      (file_size active = active_end);
    List.iter
      [ "first", first; "second", second ]
      ~f:(fun (key, event) ->
        let receipt = append store ~key [ event ] |> Disk.unwrap in
        printf "retry %s through=%d\n" key (Json.integer (Json.field receipt "through")));
    write_at base base_end "extra";
    show (reopen ());
    printf "sealed segment retained its extra bytes=%b\n" (file_size base = base_end + 5);
    Eio.Path.unlink base;
    show (reopen ()));
  [%expect
    {|
    empty prepared successor reopened through=0
    Corrupt_store
    empty authorized segment reopened through=0
    second append pending=true
    still published through=1
    pinned payload on sealed segment=old
    recovered through=2 payloads=old/new repaired=true
    retry first through=1
    retry second through=2
    Conflict
    sealed segment retained its extra bytes=true
    Corrupt_store
    |}]
;;

let%expect_test "unexpected successor bytes fence rotation and fail reopen" =
  with_store (fun _env fs root _store ->
    let reopen () =
      Session_store.For_testing.open_existing ~segment_limit_bytes:1 ~fs ~root ~workspace
    in
    let store = reopen () |> Disk.unwrap in
    ignore (create store : Jsonaf.t);
    let marker = marker fs root in
    let prior = Disk.read marker in
    let orphan = rotated_segment fs root 1 in
    Disk.write_new orphan "uncommitted";
    show (append store ~key:"blocked" [ input "blocked" "body" ]);
    show (Session_store.capture store);
    printf "marker unchanged=%b\n" (String.equal (Disk.read marker) prior);
    show (reopen ());
    Eio.Path.unlink orphan;
    let store = reopen () |> Disk.unwrap in
    printf "recovered prior prefix=%d\n" (current store |> count));
  [%expect
    {|
    Corrupt_store
    Outcome_unknown
    marker unchanged=true
    Corrupt_store
    recovered prior prefix=0
    |}]
;;

let%expect_test
    "readable history pages pin events and expose clipped text and binary links"
  =
  with_store (fun _env fs root store ->
    ignore (create store : Jsonaf.t);
    let text = String.make 4095 'x' ^ "😀tail" in
    let inputs =
      input ~text "unicode" "\255\000binary"
      :: input "opaque" "\255opaque"
      :: List.init 99 ~f:(fun index ->
        input ~text:"recorded output" ("event-" ^ Int.to_string index) "payload")
    in
    ignore (append store ~key:"readable" inputs |> Disk.unwrap : Jsonaf.t);
    let capture = current store in
    ignore
      (append store ~key:"later" [ input ~text:"not in capture" "later" "later" ]
       |> Disk.unwrap
       : Jsonaf.t);
    let files =
      Readable_history.files capture ~read_text:(fun blob ~max_bytes ->
        Session_store.read_capture_blob
          capture
          ~fs
          ~root
          blob
          ~offset:0
          ~length:(Int.min max_bytes blob.size_bytes)
        |> Disk.unwrap
        |> fst)
      |> Sequence.to_list
    in
    let first =
      List.Assoc.find_exn files "history/conversation/page-1.md" ~equal:String.equal
    in
    let second =
      List.Assoc.find_exn files "history/conversation/page-2.md" ~equal:String.equal
    in
    printf "index and two pages: %d\n" (List.length files);
    printf
      "first page ends at 100: %b\n"
      (String.is_substring first ~substring:"## Event 100\n"
       && not (String.is_substring first ~substring:"## Event 101\n"));
    printf
      "second page starts at 101: %b\n"
      (String.is_substring second ~substring:"## Event 101\n");
    printf
      "later event excluded: %b\n"
      (not (String.is_substring second ~substring:"not in capture"));
    printf
      "Unicode omitted whole: %b\n"
      (String.is_substring first ~substring:"This preview omits 8 bytes."
       && not (String.is_substring first ~substring:"😀"));
    printf
      "portable payload link: %b\n"
      (String.is_substring
         first
         ~substring:("../../portable/blobs/" ^ Json.hash "\255opaque"));
    printf
      "no fabricated binary text: %b\n"
      (String.is_substring first ~substring:"No readable text was supplied");
    printf
      "exact event identity: %b\n"
      (String.is_substring first ~substring:"\"source_id\": \"unicode\""));
  [%expect
    {|
    index and two pages: 3
    first page ends at 100: true
    second page starts at 101: true
    later event excluded: true
    Unicode omitted whole: true
    portable payload link: true
    no fabricated binary text: true
    exact event identity: true
    |}]
;;

let%expect_test "read bounds include empty capture metadata and final page flags" =
  with_store (fun _env _fs _root store ->
    ignore (create store : Jsonaf.t);
    let event =
      Session_event.Input.create
        ~client_id:"large-metadata"
        ~role:"assistant"
        ~kind:"message"
        ~phase:"completed"
        ~provenance:(Json.string (String.make 3800 'x'))
        ~payload:(Inline "body")
        ~attachments:[]
        ()
      |> Disk.unwrap
    in
    ignore (append store ~key:"large-metadata" [ event ] |> Disk.unwrap : Jsonaf.t);
    let read capture ~anchor ~max_bytes =
      History_query.read capture ~session ~anchor ~direction:After ~limit:1 ~max_bytes
    in
    let capture = current store in
    let page = read capture ~anchor:0 ~max_bytes:65_536 |> Disk.unwrap in
    let exact_bytes = Api_response.encoded_size History page in
    printf "metadata exceeds minimum budget: %b\n" (exact_bytes > 4096);
    show (read capture ~anchor:0 ~max_bytes:(exact_bytes - 1));
    let exact = read capture ~anchor:0 ~max_bytes:exact_bytes |> Disk.unwrap in
    printf
      "exact boundary fits: %b\n"
      (Api_response.encoded_size History exact = exact_bytes);
    for ordinal = 1 to 60 do
      let id = Printf.sprintf "other-%03d-%s" ordinal (String.make 70 'x') in
      let metadata =
        Session.create
          ~workspace
          ~id:(Session_id.of_string id |> Disk.unwrap)
          ~title:"Other conversation"
          ~actor
          ~scopes:[]
          ()
        |> Disk.unwrap
      in
      ignore
        (Session_store.create
           store
           metadata
           ~key:("agent:create-" ^ Int.to_string ordinal)
           ~request_hash:(hash id)
         |> Disk.unwrap
         : Jsonaf.t)
    done;
    let capture = current store in
    show (read capture ~anchor:1 ~max_bytes:4096);
    let empty = read capture ~anchor:1 ~max_bytes:65_536 |> Disk.unwrap in
    printf "empty page items: %d\n" (List.length (Json.list (Json.field empty "items"))));
  [%expect
    {|
    metadata exceeds minimum budget: true
    Blocked
    exact boundary fits: true
    Blocked
    empty page items: 0
    |}]
;;

let%expect_test
    "durable append retry, client deduplication, conflict and full opaque payload"
  =
  with_store (fun _env fs root store ->
    ignore (create store : Jsonaf.t);
    let bytes = String.make 90_000 '\255' ^ "preserved" in
    let event = input ~text:"remember violet telescope" "event-1" bytes in
    let first = append store ~key:"append-1" [ event ] |> Disk.unwrap in
    let reopened = Session_store.open_existing ~fs ~root ~workspace |> Disk.unwrap in
    let retry = append reopened ~key:"append-1" [ event ] |> Disk.unwrap in
    printf
      "same durable response: %b\n"
      (String.equal (Json.canonical first) (Json.canonical retry));
    show (append reopened ~key:"append-2" [ event ]);
    printf "committed events: %d\n" (count (current reopened));
    show (append reopened ~key:"changed" [ input "event-1" "different" ]);
    let stored = Session_store.Capture.event (current reopened) (ref_ 1) |> Disk.unwrap in
    let payload = Session_event.payload stored in
    let recovered, total =
      Session_store.read_blob_range reopened payload ~offset:0 ~length:100_000
      |> Disk.unwrap
    in
    printf "payload bytes %d identical: %b\n" total (String.equal bytes recovered);
    show
      (Session_store.lookup_receipt
         reopened
         ~key:"agent:append-1"
         ~request_hash:(hash "other")));
  [%expect
    {|
    same durable response: true
    ok
    committed events: 1
    Idempotency_conflict
    payload bytes 90009 identical: true
    Idempotency_conflict
    |}]
;;

let%expect_test
    "fixed capture reads, searchable history beyond prefix, index lag and rebuild"
  =
  with_store (fun _env fs root store ->
    ignore (create store : Jsonaf.t);
    let text =
      String.make 300_000 'x' ^ " hidden_requirement " ^ String.make 10_000 'z'
    in
    ignore
      (append store ~key:"first" [ input ~text "one" "body"; input "two" "opaque" ]
       |> Disk.unwrap
       : Jsonaf.t);
    let capture = current store in
    ignore
      (append
         store
         ~key:"later"
         [ input ~text:"hidden_requirement correction" "three" "new" ]
       |> Disk.unwrap
       : Jsonaf.t);
    printf "fixed/live bounds: %d/%d\n" (count capture) (count (current store));
    let page =
      History_query.read
        capture
        ~session
        ~anchor:0
        ~direction:After
        ~limit:1
        ~max_bytes:65_536
      |> Disk.unwrap
    in
    printf "read next: %d\n" (Json.integer (Json.field page "next_anchor"));
    let index = History_index.create ~fs ~root in
    let search index =
      History_index.search
        index
        capture
        ~text:"hidden_requirement"
        ~limit:10
        ~max_bytes:65_536
        ()
      |> Disk.unwrap
    in
    let lag = search index in
    printf "lag missing: %d\n" (Json.integer (Json.field lag "unindexed_events"));
    show (History_index.rebuild index capture);
    let result = search index in
    printf
      "hits/unsearchable: %d/%d\n"
      (List.length (Json.list (Json.field result "items")))
      (Json.integer (Json.field result "unsearchable_events"));
    let hit = List.hd_exn (Json.list (Json.field result "items")) in
    printf "offset: %d\n" (Json.integer (Json.field hit "byte_offset"));
    let restored_index = History_index.create ~fs ~root in
    ignore (History_index.rebuild restored_index capture |> Disk.unwrap : unit);
    printf
      "restart same search: %b\n"
      (String.equal (Json.canonical result) (Json.canonical (search restored_index)));
    show (History_query.get capture (ref_ 3)));
  [%expect
    {|
    fixed/live bounds: 2/3
    read next: 1
    lag missing: 2
    ok
    hits/unsearchable: 1/1
    offset: 300001
    restart same search: true
    Not_found
    |}]
;;

let%expect_test
    "fork and archived sessions retain refs, short tails repaired, corruption detected"
  =
  with_store (fun _env fs root store ->
    ignore (create store : Jsonaf.t);
    let fork_id = Session_id.of_string "fork" |> Disk.unwrap in
    let make parent =
      Session.create ~workspace ~id:fork_id ~title:"Fork" ~actor ~parent ~scopes:[] ()
      |> Disk.unwrap
    in
    show
      (Session_store.create
         store
         (make (ref_ 1))
         ~key:"agent:early-fork"
         ~request_hash:(hash "early"));
    ignore
      (append store ~key:"first" [ input ~text:"old requirement" "one" "body" ]
       |> Disk.unwrap
       : Jsonaf.t);
    show
      (Session_store.create
         store
         (make (ref_ 1))
         ~key:"agent:fork"
         ~request_hash:(hash "fork"));
    let frozen = current store in
    show
      (Session_store.archive
         store
         ~session
         ~key:"agent:archive"
         ~request_hash:(hash "archive"));
    show (append store ~key:"late" [ input "two" "new" ]);
    show (History_query.get (current store) (ref_ 1));
    let path = segment fs root in
    let committed_end = file_size path in
    write_at path committed_end "short";
    let recovered = Session_store.open_existing ~fs ~root ~workspace |> Disk.unwrap in
    printf
      "short tail repaired=%b, events=%d\n"
      (file_size path = committed_end)
      (count (current recovered));
    let ancestor =
      Session_store.capture_at recovered ~head:(Session_store.Capture.head frozen)
      |> Disk.unwrap
    in
    printf
      "captured ancestor: %b\n"
      (String.equal
         (Session_store.Capture.head_bytes frozen)
         (Session_store.Capture.head_bytes ancestor));
    let stored = Session_store.Capture.event frozen (ref_ 1) |> Disk.unwrap in
    let digest = (Session_event.payload stored).digest in
    let location = ref None in
    History_segment.scan path ~through:committed_end ~f:(fun objects ->
      List.iter objects ~f:(fun ((entry : History_segment.location), _) ->
        if History_segment.equal_kind entry.kind Blob && String.equal entry.digest digest
        then location := Some entry.offset))
    |> Disk.unwrap;
    write_at path (Option.value_exn !location) "X";
    show (Session_store.open_existing ~fs ~root ~workspace));
  [%expect
    {|
    Not_found
    ok
    ok
    Conflict
    ok
    short tail repaired=true, events=1
    captured ancestor: true
    Corrupt_store
    |}]
;;

let%expect_test
    "segment write failure fences owner and restart accepts only the verified prefix"
  =
  with_store (fun env fs root store ->
    ignore (create store : Jsonaf.t);
    let history = Eio.Path.native_exn (segment fs root) in
    Eio.Process.run (Eio.Stdenv.process_mgr env) [ "chmod"; "400"; history ];
    Exn.protect
      ~f:(fun () ->
        show (append store ~key:"interrupted" [ input "one" "body" ]);
        show (Session_store.capture store))
      ~finally:(fun () ->
        Eio.Process.run (Eio.Stdenv.process_mgr env) [ "chmod"; "600"; history ]);
    let recovered = Session_store.open_existing ~fs ~root ~workspace |> Disk.unwrap in
    printf "recovered events: %d\n" (count (current recovered));
    show (append recovered ~key:"interrupted" [ input "one" "body" ]);
    printf "retried events: %d\n" (count (current recovered)));
  [%expect
    {|
    Storage_unavailable
    Outcome_unknown
    recovered events: 0
    ok
    retried events: 1
    |}]
;;

let%expect_test "current independent schema rejects malformed heads and unknown versions" =
  let parse text = Json.parse text |> Disk.unwrap in
  let good =
    parse {|{"version":"1","workspace_id":"history-test","sequence":"0","digest":null}|}
  in
  let head = History_storage.Head.of_json good |> Disk.unwrap in
  printf
    "independent empty HEAD: %s\n"
    (Json.canonical (History_storage.Head.to_json head));
  let change key value =
    match good with
    | `Object fields -> Json.obj (List.Assoc.add fields key value ~equal:String.equal)
    | _ -> assert false
  in
  show (History_storage.Head.of_json (change "version" (Json.int 2)));
  show (History_storage.Head.of_json (change "digest" (Json.string (String.make 64 'a'))));
  show (History_storage.Head.of_json (change "future" `True));
  show (Session.Event_ref.of_json (parse {|{"session_id":"s","sequence":"0"}|}));
  show
    (Session_event.Blob_ref.of_json (parse {|{"digest":"../unsafe","size_bytes":"0"}|}));
  [%expect
    {|
    independent empty HEAD: {"digest":null,"sequence":"0","version":"1","workspace_id":"history-test"}
    Unsupported_version
    Corrupt_store
    Invalid_argument
    Invalid_argument
    Invalid_argument
    |}]
;;

let%expect_test "opaque content identity matches inline and installed blobs" =
  Quickcheck.test String.quickcheck_generator ~trials:100 ~f:(fun bytes ->
    let inline = input "source" bytes in
    let ref_ =
      Session_event.Blob_ref.create
        ~digest:(Json.hash bytes)
        ~size_bytes:(String.length bytes)
      |> Disk.unwrap
    in
    let installed =
      Session_event.Input.create
        ~client_id:"source"
        ~role:"tool"
        ~kind:"tool_result"
        ~phase:"completed"
        ~correlation:"call-1"
        ~payload:(Session_event.Content.Blob ref_)
        ~attachments:[]
        ()
      |> Disk.unwrap
    in
    if
      not
        (String.equal
           (Session_event.Input.identity_hash inline)
           (Session_event.Input.identity_hash installed))
    then failwith "inline/blob identity differs");
  print_endline "100 opaque byte identity cases passed";
  [%expect {| 100 opaque byte identity cases passed |}]
;;

let%expect_test "a repeated digest must agree on size before publication" =
  with_store (fun _env _fs _root store ->
    ignore (create store : Jsonaf.t);
    let bytes = "abc" in
    let wrong =
      Session_event.Blob_ref.create ~digest:(Json.hash bytes) ~size_bytes:2 |> Disk.unwrap
    in
    let event =
      Session_event.Input.create
        ~client_id:"item"
        ~role:"assistant"
        ~kind:"message"
        ~phase:"completed"
        ~payload:(Session_event.Content.Inline bytes)
        ~searchable_text:(Session_event.Content.Blob wrong)
        ~attachments:[]
        ()
      |> Disk.unwrap
    in
    show (append store ~key:"invalid" [ event ]);
    printf "events after rejection: %d\n" (count (current store));
    show (append store ~key:"valid" [ input ~text:bytes "item" bytes ]);
    printf "events after retry: %d\n" (count (current store)));
  [%expect
    {|
    Corrupt_store
    events after rejection: 0
    ok
    events after retry: 1
    |}]
;;

let%expect_test "searchable blob must be complete UTF-8, bodies remain opaque" =
  with_store (fun _env fs root store ->
    ignore (create store : Jsonaf.t);
    let bytes = "\255" in
    let digest = Json.hash bytes in
    Disk.write_new Eio.Path.(fs / root / "blobs" / digest) bytes;
    let ref_ = Session_event.Blob_ref.create ~digest ~size_bytes:1 |> Disk.unwrap in
    let bad =
      Session_event.Input.create
        ~client_id:"bad"
        ~role:"tool"
        ~kind:"tool_result"
        ~phase:"completed"
        ~payload:(Session_event.Content.Blob ref_)
        ~searchable_text:(Session_event.Content.Blob ref_)
        ~attachments:[]
        ()
      |> Disk.unwrap
    in
    show (append store ~key:"bad" [ bad ]);
    printf "committed after rejected text: %d\n" (count (current store)));
  [%expect
    {|
    Invalid_argument
    committed after rejected text: 0
    |}]
;;

let%expect_test "external segment replacement fences mutation and immutable capture" =
  with_store (fun _env fs root store ->
    ignore (create store : Jsonaf.t);
    let path = segment fs root in
    Disk.replace path (Disk.read path);
    show (Session_store.capture store);
    show (append store ~key:"stale" [ input "one" "body" ]);
    let recovered = Session_store.open_existing ~fs ~root ~workspace |> Disk.unwrap in
    printf "recovered exact copy events: %d\n" (count (current recovered)));
  [%expect
    {|
    Conflict
    Outcome_unknown
    recovered exact copy events: 0
    |}]
;;

let%expect_test "portable loose base activates lazily and preserves cold ancestor bytes" =
  with_store (fun _env source_fs source source_store ->
    ignore (create source_store : Jsonaf.t);
    ignore
      (append source_store ~key:"base" [ input "base" "portable" ] |> Disk.unwrap
       : Jsonaf.t);
    let base = current source_store in
    with_store (fun _env fs root _store ->
      let history = Eio.Path.(fs / root / "history") in
      Disk.ensure_directory history;
      Disk.ensure_directory Eio.Path.(history / "batches");
      List.iter
        (Session_store.Capture.portable_files base)
        ~f:(fun (relative, digest, size) ->
          let location =
            Session_store.Capture.portable_file base ~relative |> Disk.unwrap
          in
          let actual_digest, actual_size =
            File_content.Location.copy
              location
              ~root:Eio.Path.(source_fs / source)
              ~dst:Eio.Path.(fs / root / relative)
              ~max_bytes:4096
            |> Disk.unwrap
          in
          assert (String.equal actual_digest digest && actual_size = size));
      let head_bytes = Session_store.Capture.head_bytes base in
      Disk.write_new Eio.Path.(history / "HEAD.json") head_bytes;
      let reopen () = Session_store.open_existing ~fs ~root ~workspace |> Disk.unwrap in
      let migrated = reopen () in
      printf
        "read-only base open leaves segment absent=%b\n"
        (match Eio.Path.kind ~follow:false (segment fs root) with
         | `Not_found -> true
         | _ -> false);
      let exact_base =
        append migrated ~key:"base" [ input "base" "portable" ] |> Disk.unwrap
      in
      printf
        "base exact retry through=%d\n"
        (Json.field exact_base "through" |> Json.integer);
      let native =
        append migrated ~key:"native" [ input "native" "segmented" ] |> Disk.unwrap
      in
      printf "native suffix through=%d\n" (Json.field native "through" |> Json.integer);
      let native_head = Session_store.last_committed_head migrated in
      for index = 1 to 9 do
        let id = "later-" ^ Int.to_string index in
        ignore (append migrated ~key:id [ input id id ] |> Disk.unwrap : Jsonaf.t)
      done;
      let recovered = reopen () in
      printf
        "loose base HEAD unchanged=%b\n"
        (String.equal head_bytes (Disk.read Eio.Path.(history / "HEAD.json")));
      let live = current recovered in
      assert (Option.is_none (Session_store.Capture.recent_capture live native_head));
      let cold =
        Session_store.resolve_capture live ~fs ~root ~head:native_head |> Disk.unwrap
      in
      let read sequence length =
        let event = Session_store.Capture.event cold (ref_ sequence) |> Disk.unwrap in
        Session_store.read_capture_blob
          cold
          ~fs
          ~root
          (Session_event.payload event)
          ~offset:0
          ~length
        |> Disk.unwrap
        |> fst
      in
      printf "cold head through=%d payloads=%s/%s\n" (count cold) (read 1 8) (read 2 9);
      let planning_bytes =
        Session_store.inline_blob_for_planning recovered ~digest:(hash "segmented")
        |> Disk.unwrap
      in
      printf "segment-only bytes for planning=%s\n" (Option.value_exn planning_bytes);
      Eio.Path.unlink (segment fs root);
      show (Session_store.open_existing ~fs ~root ~workspace)));
  [%expect
    {|
    read-only base open leaves segment absent=true
    base exact retry through=1
    native suffix through=2
    loose base HEAD unchanged=true
    cold head through=2 payloads=portable/segmented
    segment-only bytes for planning=segmented
    Corrupt_store
    |}]
;;

let%expect_test "durable history activity has sequence bounds and no transcript bodies" =
  with_store (fun _env fs root store ->
    ignore (create store : Jsonaf.t);
    ignore
      (append store ~key:"batch" [ input "one" "PRIVATE_TRANSCRIPT"; input "two" "body" ]
       |> Disk.unwrap
       : Jsonaf.t);
    let activity = Session_store.Capture.activity (current store) in
    printf
      "newest revisions: %s\n"
      (String.concat
         ~sep:","
         (List.map activity ~f:(fun event -> Json.text (Json.field event "revision"))));
    let append = List.hd_exn activity in
    let changes = Json.list (Json.field append "changes") |> List.hd_exn |> Json.list in
    printf "append metadata: %s\n" (Json.canonical (List.nth_exn changes 1));
    printf
      "transcript excluded: %b\n"
      (not
         (String.is_substring
            (Json.canonical (`Array activity))
            ~substring:"PRIVATE_TRANSCRIPT"));
    let recovered = Session_store.open_existing ~fs ~root ~workspace |> Disk.unwrap in
    printf
      "recovery same activity: %b\n"
      (String.equal
         (Json.canonical (`Array activity))
         (Json.canonical (`Array (Session_store.Capture.activity (current recovered))))));
  [%expect
    {|
    newest revisions: 2,1
    append metadata: {"appended_events":"2","first_sequence":"1","last_sequence":"2","session_id":"conversation","through":"2"}
    transcript excluded: true
    recovery same activity: true
    |}]
;;

let%expect_test "search snippets remain UTF-8 when stream reads split a scalar" =
  with_store (fun _env fs root store ->
    ignore (create store : Jsonaf.t);
    let cases =
      [ "\194\162", 1
      ; "\226\130\172", 1
      ; "\226\130\172", 2
      ; "\240\159\152\128", 1
      ; "\240\159\152\128", 2
      ; "\240\159\152\128", 3
      ]
    in
    let inputs =
      List.mapi cases ~f:(fun index (scalar, split_bytes) ->
        let needle = "needle" ^ Int.to_string index in
        let text =
          String.make 262_040 'a'
          ^ needle
          ^ String.make (262_144 - split_bytes - 262_040 - String.length needle) 'b'
          ^ scalar
          ^ String.make 1000 'z'
        in
        input ~text (Int.to_string index) "body")
    in
    ignore (append store ~key:"unicode-boundaries" inputs |> Disk.unwrap : Jsonaf.t);
    let capture = current store in
    let index = History_index.create ~fs ~root in
    History_index.rebuild index capture |> Disk.unwrap;
    List.iteri cases ~f:(fun ordinal _ ->
      let result =
        History_index.search
          index
          capture
          ~text:("needle" ^ Int.to_string ordinal)
          ~limit:10
          ~max_bytes:65_536
          ()
        |> Disk.unwrap
      in
      let hits = Json.list (Json.field result "items") in
      let hit = List.hd_exn hits in
      printf
        "%d: %d hit at %d\n"
        ordinal
        (List.length hits)
        (Json.integer (Json.field hit "byte_offset"))));
  [%expect
    {|
    0: 1 hit at 262040
    1: 1 hit at 262040
    2: 1 hit at 262040
    3: 1 hit at 262040
    4: 1 hit at 262040
    5: 1 hit at 262040
    |}]
;;

let%expect_test "recovery checks searchable text and reference sizes across frames" =
  let replay ~earlier ~size_bytes bytes =
    with_store (fun _env fs root store ->
      ignore (create store : Jsonaf.t);
      if earlier
      then
        ignore
          (append store ~key:"opaque" [ input ~text:"already searchable" "opaque" bytes ]
           |> Disk.unwrap
           : Jsonaf.t);
      let prior = current store in
      let sequence = count prior + 1 in
      let blob =
        Session_event.Blob_ref.create ~digest:(Json.hash bytes) ~size_bytes |> Disk.unwrap
      in
      let input =
        Session_event.Input.create
          ~client_id:"referenced-text"
          ~role:"assistant"
          ~kind:"message"
          ~phase:"completed"
          ~payload:(Blob blob)
          ~searchable_text:(Blob blob)
          ~attachments:[]
          ()
        |> Disk.unwrap
      in
      let event =
        Session_event.commit
          input
          ~ref_:(ref_ sequence)
          ~actor
          ~run:None
          ~install:(fun _ -> blob)
      in
      let batch =
        History_storage.Batch.create
          ~workspace
          ~sequence:(Session_store.Capture.sequence prior + 1)
          ~previous:(Session_store.Capture.head prior)
          ~key:"agent:referenced-text"
          ~request_hash:(hash "referenced-text")
          ~change:
            (Json.obj
               [ "kind", Json.string "append"
               ; "session_id", Session_id.jsonaf_of_t session
               ; "actor", Id.Actor.jsonaf_of_t actor
               ; "run", `Null
               ; "committed_at_unix_ms", `Null
               ; "events", `Array [ Session_event.to_json event ]
               ])
          ~response:
            (Json.obj
               [ "durable", `True
               ; "session_id", Session_id.jsonaf_of_t session
               ; "through", Json.int sequence
               ; "events", `Array [ Session.Event_ref.to_json (ref_ sequence) ]
               ])
        |> Disk.unwrap
        |> History_storage.Batch.to_json
      in
      segment_append
        (segment fs root)
        (batch_object batch :: (if earlier then [] else [ blob_object bytes ]));
      show (Session_store.open_existing ~fs ~root ~workspace))
  in
  replay ~earlier:false ~size_bytes:1 "\255";
  replay ~earlier:true ~size_bytes:1 "\255";
  replay ~earlier:true ~size_bytes:2 "é";
  replay ~earlier:true ~size_bytes:1 "é";
  [%expect
    {|
    Invalid_argument
    Invalid_argument
    ok
    Corrupt_store
    |}]
;;

let%expect_test "rehashed history batches cannot forge attribution or durable receipts" =
  let update json key value =
    match json with
    | `Object fields -> Json.obj (List.Assoc.add fields key value ~equal:String.equal)
    | _ -> assert false
  in
  with_store (fun _env fs root store ->
    ignore (create store : Jsonaf.t);
    let batch capture = captured_batch capture ~fs ~root in
    let created = current store |> batch in
    ignore
      (append store ~key:"append" [ input "one" "first"; input "two" "second" ]
       |> Disk.unwrap
       : Jsonaf.t);
    let appended = current store |> batch in
    Session_store.archive
      store
      ~session
      ~key:"agent:archive"
      ~request_hash:(hash "archive")
    |> Disk.unwrap
    |> ignore;
    let archived = current store |> batch in
    let change = Json.field appended "change" in
    let response = Json.field appended "response" in
    let event_attribution key value =
      let events =
        Json.list (Json.field change "events")
        |> List.map ~f:(fun event -> update event key value)
      in
      update appended "change" (update change "events" (`Array events))
    in
    let metadata_response original =
      let response = Json.field original "response" in
      let metadata = Json.field response "session" in
      update
        original
        "response"
        (update response "session" (update metadata "title" (Json.string "Forged title")))
    in
    let cases =
      [ "create metadata", metadata_response created
      ; "archive metadata", metadata_response archived
      ; "receipt actor", update appended "key" (Json.string "other:append")
      ; "event actor", event_attribution "actor" (Json.string "other")
      ; "event run", event_attribution "run" (Json.string "other")
      ; "watermark", update appended "response" (update response "through" (Json.int 99))
      ; ( "missing event"
        , update
            appended
            "response"
            (update
               response
               "events"
               (`Array [ List.hd_exn (Json.list (Json.field response "events")) ])) )
      ; ( "unknown receipt field"
        , update appended "response" (update response "future" `True) )
      ; "empty mutation", update appended "key" (Json.string "agent:")
      ]
    in
    List.iter cases ~f:(fun (label, json) ->
      with_store (fun _env target_fs target _store ->
        Disk.ensure_directory Eio.Path.(target_fs / target / "history");
        Disk.write_new (marker target_fs target) (Disk.read (marker fs root));
        let path = segment target_fs target in
        History_segment.create path |> Disk.unwrap;
        let sequence = Json.integer (Json.field json "sequence") in
        if sequence > 1 then segment_append path [ batch_object created ];
        if sequence > 2
        then
          segment_append
            path
            [ batch_object appended; blob_object "first"; blob_object "second" ];
        let objects =
          batch_object json
          :: (if sequence = 2 then [ blob_object "first"; blob_object "second" ] else [])
        in
        segment_append path objects;
        printf "%s: " label;
        show (Session_store.open_existing ~fs:target_fs ~root:target ~workspace))));
  [%expect
    {|
    create metadata: Corrupt_store
    archive metadata: Corrupt_store
    receipt actor: Corrupt_store
    event actor: Corrupt_store
    event run: Corrupt_store
    watermark: Corrupt_store
    missing event: Corrupt_store
    unknown receipt field: Invalid_argument
    empty mutation: Corrupt_store
    |}]
;;
