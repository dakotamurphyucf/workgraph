open Core
open Workgraph

let unwrap = Disk.unwrap
let session = History_test.session
let actor = History_test.actor
let input = History_test.input

let buffer store ?(available_bytes = Int.max_value) ?validate session key hash inputs =
  Session_store.buffer_append
    store
    ~session
    ~actor
    ~inputs
    ~key:("agent:" ^ key)
    ~request_hash:(Json.hash hash)
    ~available_bytes
    ?validate
    ()
;;

let inspect_receipt result =
  let response = unwrap result in
  printf
    "durable=%b through=%s\n"
    (match Json.field response "durable" with
     | `True -> true
     | `False -> false
     | _ -> failwith "expected durability flag")
    (Json.optional response "through" |> Option.value_map ~default:"none" ~f:Json.text)
;;

let%expect_test "buffered appends group across sessions and publish exact retry receipts" =
  History_test.with_store (fun _env fs root store ->
    ignore (History_test.create store : Jsonaf.t);
    let second = Session_id.of_string "second" |> unwrap in
    let metadata =
      Session.create
        ~workspace:History_test.workspace
        ~id:second
        ~title:"Second"
        ~actor
        ~scopes:[]
        ()
      |> unwrap
    in
    Session_store.create
      store
      metadata
      ~key:"agent:create-second"
      ~request_hash:(Json.hash "create-second")
    |> unwrap
    |> ignore;
    let one = input "one" "body" in
    let two = input "two" "second body" in
    let before = History_test.current store in
    inspect_receipt (buffer store session "buffer-one" "one" [ one ]);
    let bytes = Session_store.buffered_bytes store in
    inspect_receipt (buffer store ~available_bytes:0 session "buffer-one" "one" [ one ]);
    printf
      "exact retry retains byte count=%b\n"
      (Session_store.buffered_bytes store = bytes);
    History_test.show (buffer store session "buffer-one" "changed" [ one ]);
    History_test.show
      (buffer store session "client-conflict" "changed" [ input "one" "changed" ]);
    History_test.show (buffer store ~available_bytes:1 second "buffer-two" "two" [ two ]);
    inspect_receipt (buffer store second "buffer-two" "two" [ two ]);
    inspect_receipt (buffer store session "buffer-three" "three" [ one; two ]);
    let pending = History_test.current store in
    printf
      "pending publishes no head=%b\n"
      (Option.equal
         String.equal
         (Session_store.Capture.head before)
         (Session_store.Capture.head pending));
    printf
      "pending payload installed=%b\n"
      (match
         Eio.Path.kind ~follow:false Eio.Path.(fs / root / "blobs" / Json.hash "body")
       with
       | `Not_found -> false
       | _ -> true);
    printf "published=%b\n" (Session_store.flush_buffered store () |> unwrap);
    let committed = History_test.current store in
    let physical_loose = Eio.Path.(fs / root / "blobs" / Json.hash "body") in
    let event = Session_store.Capture.event committed (History_test.ref_ 1) |> unwrap in
    let body, _ =
      Session_store.read_capture_blob
        committed
        ~fs
        ~root
        (Session_event.payload event)
        ~offset:0
        ~length:4
      |> unwrap
    in
    printf
      "committed segment payload=%s, no loose payload=%b\n"
      body
      (match Eio.Path.kind ~follow:false physical_loose with
       | `Not_found -> true
       | _ -> false);
    printf
      "head advanced by %d through=%d/%d bytes=%d\n"
      (Session_store.Capture.sequence committed - Session_store.Capture.sequence before)
      (Session_store.Capture.upper_bound committed ~session)
      (Session_store.Capture.upper_bound committed ~session:second)
      (Session_store.buffered_bytes store);
    let check store =
      inspect_receipt (buffer store ~available_bytes:0 session "buffer-one" "one" [ one ]);
      inspect_receipt (buffer store ~available_bytes:0 second "buffer-two" "two" [ two ]);
      inspect_receipt
        (buffer store ~available_bytes:0 session "buffer-three" "three" [ one; two ])
    in
    check store;
    let reopened =
      Session_store.open_existing ~fs ~root ~workspace:History_test.workspace |> unwrap
    in
    check reopened;
    printf "empty flush=%b\n" (Session_store.flush_buffered reopened () |> unwrap));
  [%expect
    {|
    durable=false through=none
    durable=false through=none
    exact retry retains byte count=true
    Idempotency_conflict
    Idempotency_conflict
    Blocked
    durable=false through=none
    durable=false through=none
    pending publishes no head=true
    pending payload installed=false
    published=true
    committed segment payload=body, no loose payload=true
    head advanced by 3 through=2/1 bytes=0
    durable=true through=1
    durable=true through=1
    durable=true through=2
    durable=true through=1
    durable=true through=1
    durable=true through=2
    empty flush=false
    |}]
;;

let%expect_test "a failed buffered publication fences and exact retries survive recovery" =
  History_test.with_store (fun _env fs root store ->
    ignore (History_test.create store : Jsonaf.t);
    let original = History_test.current store in
    let append store = buffer store session "failed" "failed" [ input "failed" "body" ] in
    inspect_receipt (append store);
    let marker = History_test.marker fs root in
    let valid_marker = Disk.read marker in
    Disk.replace marker "wrong activation";
    History_test.show (Session_store.flush_buffered store ());
    History_test.show (append store);
    printf "failed group retained bytes=%d\n" (Session_store.buffered_bytes store);
    print_endline
      (Session_store.with_buffer_admission
         store
         ~on_open:(fun _ -> failwith "fenced journal offered admission")
         ~f:(fun () -> "fenced journal ran publication without an offer"));
    Disk.replace marker valid_marker;
    let reopened =
      Session_store.open_existing ~fs ~root ~workspace:History_test.workspace |> unwrap
    in
    let recovered = History_test.current reopened in
    printf
      "recovered previous head=%b\n"
      (Option.equal
         String.equal
         (Session_store.Capture.head original)
         (Session_store.Capture.head recovered));
    inspect_receipt (append reopened);
    (* A strict append is a barrier, including when the buffered timer has not run. *)
    inspect_receipt (History_test.append reopened ~key:"strict" [ input "strict" "next" ]);
    inspect_receipt (append reopened));
  [%expect
    {|
    durable=false through=none
    Outcome_unknown
    Outcome_unknown
    failed group retained bytes=0
    fenced journal ran publication without an offer
    recovered previous head=true
    durable=false through=none
    durable=true through=2
    durable=true through=1
    |}]
;;

let%expect_test "buffered capacity bounds new admissions and validates durable retries" =
  History_test.with_store (fun _env _fs _root store ->
    ignore (History_test.create store : Jsonaf.t);
    let event = input "event" "body" in
    let checks = ref 0 in
    let append key =
      buffer store ~validate:(fun () -> Int.incr checks) session key key [ event ]
    in
    for index = 1 to 128 do
      ignore (append (Int.to_string index) |> unwrap : Jsonaf.t)
    done;
    History_test.show (append "over-capacity");
    inspect_receipt (append "128");
    printf "owner checks while pending=%d\n" !checks;
    ignore (Session_store.flush_buffered store () |> unwrap : bool);
    inspect_receipt (append "128");
    printf "owner checks for durable receipt=%d\n" !checks;
    inspect_receipt (append "over-capacity"));
  [%expect
    {|
    Blocked
    durable=false through=none
    owner checks while pending=0
    durable=true through=1
    owner checks for durable receipt=1
    durable=false through=none
    |}]
;;

let%expect_test "a detached group leaves published captures and later appends independent"
  =
  History_test.with_store (fun _env _fs _root store ->
    ignore (History_test.create store : Jsonaf.t);
    let first = input "one" "body" in
    let second = input "two" "body" in
    let append key input = buffer store session key key [ input ] in
    inspect_receipt (append "one" first);
    let first_bytes = Session_store.buffered_bytes store in
    let plan =
      Session_store.start_buffered_flush store () |> unwrap |> Option.value_exn
    in
    inspect_receipt (append "one" first);
    inspect_receipt (append "two" second);
    let total_bytes = Session_store.buffered_bytes store in
    printf "both groups charged=%b\n" (total_bytes > first_bytes);
    let written = Session_store.Buffered_flush.persist plan in
    printf
      "before finalizing through=%d\n"
      (History_test.current store |> History_test.count);
    printf
      "first finalized=%b\n"
      (Session_store.finish_buffered_flush store plan written |> unwrap);
    printf
      "remaining charged=%b\n"
      (Session_store.buffered_bytes store = total_bytes - first_bytes);
    inspect_receipt (append "one" first);
    inspect_receipt (append "two" second);
    ignore (Session_store.flush_buffered store () |> unwrap : bool);
    inspect_receipt (append "two" second));
  [%expect
    {|
    durable=false through=none
    durable=false through=none
    durable=false through=none
    both groups charged=true
    before finalizing through=0
    first finalized=true
    remaining charged=true
    durable=true through=1
    durable=false through=none
    durable=true through=2
    |}]
;;

let%expect_test "buffered publication revalidates referenced blobs" =
  History_test.with_store (fun _env fs root store ->
    ignore (History_test.create store : Jsonaf.t);
    let segment = History_test.segment fs root in
    let previous_bytes = Disk.read segment in
    let bytes = "valid" in
    let blob =
      Session_event.Blob_ref.create
        ~digest:(Json.hash bytes)
        ~size_bytes:(String.length bytes)
      |> unwrap
    in
    let path = Eio.Path.(fs / root / "blobs" / blob.digest) in
    Disk.write_new path bytes;
    let event =
      Session_event.Input.create
        ~client_id:"referenced"
        ~role:"assistant"
        ~kind:"message"
        ~phase:"completed"
        ~payload:(Blob blob)
        ~attachments:[]
        ()
      |> unwrap
    in
    let append store = buffer store session "referenced" "referenced" [ event ] in
    inspect_receipt (append store);
    Disk.replace path "wrong";
    History_test.show (Session_store.flush_buffered store ());
    History_test.show (Session_store.capture store);
    printf
      "history segment unchanged=%b\n"
      (String.equal previous_bytes (Disk.read segment));
    Disk.replace path bytes;
    let recovered =
      Session_store.open_existing ~fs ~root ~workspace:History_test.workspace |> unwrap
    in
    inspect_receipt (append recovered);
    History_test.show (Session_store.flush_buffered recovered ());
    inspect_receipt (append recovered));
  [%expect
    {|
    durable=false through=none
    Outcome_unknown
    Outcome_unknown
    history segment unchanged=true
    durable=false through=none
    ok
    durable=true through=1
    |}]
;;

let%expect_test "a scoped admission window returns only its accepted volatile prefix" =
  History_test.with_store (fun env _fs _root store ->
    ignore (History_test.create store : Jsonaf.t);
    let durable = input "durable" "durable body" in
    let detached = input "detached" "detached body" in
    let incoming = input ~text:"searchable" "incoming" "incoming body" in
    ignore (History_test.append store ~key:"durable" [ durable ] |> unwrap : Jsonaf.t);
    ignore (buffer store session "detached" "detached" [ detached ] |> unwrap : Jsonaf.t);
    let detached_bytes = Session_store.buffered_bytes store in
    let plan =
      Session_store.start_buffered_flush store () |> unwrap |> Option.value_exn
    in
    let detached_blob =
      Session_event.Blob_ref.create
        ~digest:(Json.hash "detached body")
        ~size_bytes:(String.length "detached body")
      |> unwrap
    in
    let referenced_event client_id ~payload ?searchable_text ~attachments () =
      Session_event.Input.create
        ~client_id
        ~role:"assistant"
        ~kind:"message"
        ~phase:"completed"
        ~payload
        ?searchable_text
        ~attachments
        ()
      |> unwrap
    in
    let try_append window ?(available_bytes = Int.max_value) key input =
      Session_store.Buffer_admission.try_append
        window
        ~session
        ~actor
        ~inputs:[ input ]
        ~key:("agent:" ^ key)
        ~request_hash:(Json.hash key)
        ~available_bytes
        ()
    in
    let offer, publish = Eio.Promise.create () in
    let exception Interrupt_write of int * Jsonaf.t in
    let charged_bytes, response =
      try
        Session_store.with_buffer_admission
          store
          ~on_open:(Eio.Promise.resolve publish)
          ~f:(fun () ->
            let response, bytes =
              Eio.Domain_manager.run (Eio.Stdenv.domain_mgr env) (fun () ->
                let window = Eio.Promise.await offer in
                assert (Option.is_none (try_append window "durable" durable));
                let payload =
                  referenced_event
                    "payload"
                    ~payload:(Blob detached_blob)
                    ~attachments:[]
                    ()
                in
                let searchable =
                  referenced_event
                    "searchable"
                    ~payload:(Inline "inline")
                    ~searchable_text:(Blob detached_blob)
                    ~attachments:[]
                    ()
                in
                let attached =
                  referenced_event
                    "attached"
                    ~payload:(Inline "inline")
                    ~attachments:[ detached_blob ]
                    ()
                in
                List.iter
                  [ "payload", payload; "searchable", searchable; "attached", attached ]
                  ~f:(fun (key, event) ->
                    assert (Option.is_none (try_append window key event)));
                let _, bytes =
                  try_append window "detached" detached |> Option.value_exn |> unwrap
                in
                assert (bytes = detached_bytes);
                (match try_append window ~available_bytes:1 "incoming" incoming with
                 | Some (Error { Problem.kind = Blocked; _ }) -> ()
                 | Some (Ok _) | Some (Error _) | None -> failwith "expected byte limit");
                try_append window "incoming" incoming |> Option.value_exn |> unwrap)
            in
            raise (Interrupt_write (bytes, response)))
      with
      | Interrupt_write (bytes, response) -> bytes, response
    in
    inspect_receipt (Ok response);
    let window = Eio.Promise.await offer in
    printf
      "closed handle defers=%b\n"
      (Option.is_none (try_append window "closed" incoming));
    printf
      "accepted bytes returned to owner=%b\n"
      (charged_bytes > detached_bytes
       && Session_store.buffered_bytes store = charged_bytes);
    printf "committed through=%d\n" (History_test.current store |> History_test.count);
    ignore
      (Session_store.finish_buffered_flush
         store
         plan
         (Session_store.Buffered_flush.persist plan)
       |> unwrap
       : bool);
    inspect_receipt (buffer store session "incoming" "incoming" [ incoming ]);
    ignore (Session_store.flush_buffered store () |> unwrap : bool);
    inspect_receipt (buffer store session "incoming" "incoming" [ incoming ]));
  [%expect
    {|
    durable=false through=none
    closed handle defers=true
    accepted bytes returned to owner=true
    committed through=1
    durable=false through=none
    durable=true through=3
    |}]
;;
