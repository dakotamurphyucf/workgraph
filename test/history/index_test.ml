open Core
open Workgraph

let unwrap = Disk.unwrap

let source_path fs root capture ref_ =
  let event = Session_store.Capture.event capture ref_ |> unwrap in
  let blob = Session_event.searchable_text event |> Option.value_exn in
  Eio.Path.(fs / root / "blobs" / blob.digest)
;;

let search
      index
      capture
      ?session
      ?kinds
      ?after
      ?(limit = 100)
      ?(max_bytes = 65536)
      ~text
      ()
  =
  History_index.search index capture ~text ?session ?kinds ?after ~limit ~max_bytes ()
;;

let hits result =
  Json.field result "items"
  |> Json.list
  |> List.map ~f:(fun hit ->
    let ref_ = Json.field hit "event_ref" in
    let session = Json.field ref_ "session_id" |> Json.text in
    let sequence = Json.field ref_ "sequence" |> Json.text in
    let offset = Json.field hit "byte_offset" |> Json.integer in
    sprintf "%s/%s@%d" session sequence offset)
  |> String.concat ~sep:","
;;

let show result =
  let count key = Json.field result key |> Json.integer in
  let indexed =
    Json.field result "coverage"
    |> Json.list
    |> List.map ~f:(fun row ->
      Json.field row "indexed_through" |> Json.integer |> Int.to_string)
    |> String.concat ~sep:","
  in
  printf
    "hits=[%s] unindexed=%d unsearchable=%d coverage=[%s]\n"
    (hits result)
    (count "unindexed_events")
    (count "unsearchable_events")
    indexed
;;

let%expect_test "new coverage and miss prefixes do not drift across pinned heads" =
  History_test.with_store (fun _env fs root store ->
    ignore (History_test.create store : Jsonaf.t);
    let other = Session_id.of_string "z-other" |> unwrap in
    let metadata =
      Session.create
        ~workspace:History_test.workspace
        ~id:other
        ~title:"Other"
        ~actor:History_test.actor
        ~scopes:[]
        ()
      |> unwrap
    in
    ignore
      (Session_store.create
         store
         metadata
         ~key:"agent:other"
         ~request_hash:(Json.hash "other")
       |> unwrap
       : Jsonaf.t);
    let append key inputs =
      ignore (History_test.append store ~key inputs |> unwrap : Jsonaf.t)
    in
    let input = History_test.input in
    let long = Loose_blob_fixture.content ~fs ~root (String.make 33000 'x') in
    append
      "base"
      [ Loose_blob_fixture.input ~searchable_text:long ~payload:(Inline "opaque") "long"
      ; input "absent" "opaque"
      ];
    let before = History_test.current store in
    let index = History_index.create ~fs ~root in
    History_index.rebuild index before |> unwrap;
    let scoped capture text =
      search index capture ~session:History_test.session ~text () |> unwrap
    in
    show (scoped before "miss ç-É");
    append
      "active"
      [ input ~text:"🧪 MiSs ç-É!" "addition" "opaque"; input "absent-2" "opaque" ];
    ignore
      (Session_store.append
         store
         ~session:other
         ~actor:History_test.actor
         ~key:"agent:other-event"
         ~request_hash:(Json.hash "other-event")
         ~inputs:[ input ~text:"miss ç-É" "other" "opaque" ]
         ()
       |> unwrap
       : Jsonaf.t);
    let after = History_test.current store in
    show (scoped after "MISS ç-É");
    let prior_file = source_path fs root before (History_test.ref_ 1) in
    (* The long document is no longer readable. An exhaustive miss
       was verified while it was intact. A retained prefix remains valid
       even when a newer event introduces a hit. *)
    Eio.Path.unlink prior_file;
    History_index.rebuild index after |> unwrap;
    show (scoped after "MISS ç-É");
    History_index.rebuild index before |> unwrap;
    show (scoped before "miss ç-É");
    let after_event = History_test.ref_ 2 in
    show
      (search
         index
         after
         ~text:"MISS ç-É"
         ~after:after_event
         ~kinds:[ "tool_result"; "tool_result" ]
         ()
       |> unwrap);
    show (search index after ~text:"MISS ç-É" ~kinds:[ "message" ] () |> unwrap);
    show (search index after ~text:"Ç" ~after:after_event () |> unwrap);
    show (search index after ~text:"-" ~after:after_event () |> unwrap));
  [%expect
    {|
    hits=[] unindexed=0 unsearchable=1 coverage=[2,0]
    hits=[] unindexed=2 unsearchable=2 coverage=[2,0]
    hits=[conversation/3@5] unindexed=0 unsearchable=2 coverage=[4,1]
    hits=[] unindexed=0 unsearchable=1 coverage=[2,0]
    hits=[conversation/3@5,z-other/1@0] unindexed=0 unsearchable=2 coverage=[4,1]
    hits=[] unindexed=0 unsearchable=0 coverage=[4,1]
    hits=[] unindexed=0 unsearchable=2 coverage=[4,1]
    hits=[conversation/3@12,z-other/1@7] unindexed=0 unsearchable=2 coverage=[4,1]
    |}]
;;

let%expect_test "a disk-backed match verifies the bytes that produced it" =
  History_test.with_store (fun _env fs root store ->
    ignore (History_test.create store : Jsonaf.t);
    let original = String.make 33000 'x' ^ " verified needle" in
    let searchable_text = Loose_blob_fixture.content ~fs ~root original in
    ignore
      (History_test.append
         store
         ~key:"original"
         [ Loose_blob_fixture.input ~searchable_text ~payload:(Inline "opaque") "disk" ]
       |> unwrap
       : Jsonaf.t);
    let capture = History_test.current store in
    let index = History_index.create ~fs ~root in
    History_index.rebuild index capture |> unwrap;
    let file = source_path fs root capture (History_test.ref_ 1) in
    Disk.replace file ("forged needle " ^ String.make (String.length original - 14) 'x');
    search index capture ~text:"needle" () |> History_test.show;
    Disk.replace file original;
    show (search index capture ~text:"NEEDLE" () |> unwrap));
  [%expect
    {|
    Corrupt_store
    hits=[conversation/1@33010] unindexed=0 unsearchable=0 coverage=[1]
    |}]
;;

let%expect_test "search pagination retains a fitting cursor across longer session IDs" =
  History_test.with_store (fun _env fs root store ->
    let create name =
      let id = Session_id.of_string name |> unwrap in
      let metadata =
        Session.create
          ~workspace:History_test.workspace
          ~id
          ~title:"Title"
          ~actor:History_test.actor
          ~scopes:[]
          ()
        |> unwrap
      in
      ignore
        (Session_store.create
           store
           metadata
           ~key:("agent:" ^ name)
           ~request_hash:(Json.hash name)
         |> unwrap
         : Jsonaf.t);
      id
    in
    let short = create "a" in
    let long = create (String.make 96 'z') in
    let event sequence text =
      Session_event.Input.create
        ~client_id:("event-" ^ Int.to_string sequence)
        ~role:(String.make 256 'r')
        ~kind:(String.make 256 'k')
        ~phase:"done"
        ~payload:(Inline text)
        ~searchable_text:(Inline text)
        ~attachments:[]
        ()
      |> unwrap
    in
    let append session key inputs =
      ignore
        (Session_store.append
           store
           ~session
           ~actor:History_test.actor
           ~inputs
           ~key:("agent:" ^ key)
           ~request_hash:(Json.hash key)
           ()
         |> unwrap
         : Jsonaf.t)
    in
    let hit_text = "needle" ^ String.make 500 'x' in
    append short "first" (List.init 4 ~f:(fun sequence -> event sequence hit_text));
    append long "second" [ event 0 "none"; event 1 hit_text ];
    let capture = History_test.current store in
    let index = History_index.create ~fs ~root in
    History_index.rebuild index capture |> unwrap;
    let max_bytes = 5260 in
    let page ?after () =
      let result = search index capture ?after ~max_bytes ~text:"needle" () |> unwrap in
      if Api_response.encoded_size History result > max_bytes
      then failwith "page exceeds budget";
      result
    in
    let show_ref (ref_ : Session.Event_ref.t) =
      let name =
        if Session_id.equal short ref_.session
        then "short"
        else if Session_id.equal long ref_.session
        then "long"
        else failwith "unknown session"
      in
      sprintf "%s/%d" name ref_.sequence
    in
    let show_page result =
      let refs =
        Json.field result "items"
        |> Json.list
        |> List.map ~f:(fun hit ->
          Json.field hit "event_ref" |> Session.Event_ref.of_json |> unwrap |> show_ref)
      in
      print_endline (String.concat ~sep:"," refs)
    in
    let first = page () in
    show_page first;
    let next = Json.field first "next" |> Session.Event_ref.of_json |> unwrap in
    printf "next=%s\n" (show_ref next);
    let second = page ~after:next () in
    show_page second;
    printf "next=%s\n" (Json.field second "next" |> Json.canonical));
  [%expect
    {|
    short/1,short/2,short/3,short/4
    next=short/4
    long/2
    next=null
    |}]
;;
