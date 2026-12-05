open Core

let max_cached_document_bytes = 32 * 1024
let max_cached_documents = 16_384
let max_cached_text_bytes = 16 * 1024 * 1024

type t =
  { fs : Eio.Fs.dir_ty Eio.Path.t
  ; root : string
  ; mutable indexed : String.Set.t
  ; mutable finished_head : string option option
  ; texts : string String.Table.t
  ; mutable text_bytes : int
  }

let create ~fs ~root =
  { fs
  ; root
  ; indexed = String.Set.empty
  ; finished_head = None
  ; texts = String.Table.create ()
  ; text_bytes = 0
  }
;;

let path t relative = Eio.Path.(t.fs / t.root / relative)
let name event = Session_event.identity_hash event ^ ".text"
let index_path t event = path t (".local/history-index/" ^ name event)

let all_events capture =
  List.concat_map (Session_store.Capture.sessions capture) ~f:(fun metadata ->
    Session_store.Capture.events capture ~session:(Session.id metadata))
;;

let finished t capture =
  Option.value_map t.finished_head ~default:false ~f:(fun head ->
    Option.equal String.equal head (Session_store.Capture.head capture))
;;

let validate_document t event (reference : Session_event.Blob_ref.t) =
  let source = path t ("blobs/" ^ reference.digest) in
  let matches (digest, size) =
    String.equal digest reference.digest && size = reference.size_bytes
  in
  let small =
    reference.size_bytes <= max_cached_document_bytes
    && (not (Hashtbl.mem t.texts reference.digest))
    && Hashtbl.length t.texts < max_cached_documents
    && t.text_bytes + reference.size_bytes <= max_cached_text_bytes
  in
  let bytes =
    if small
    then (
      let bytes = Disk.read_with_limit source ~max_bytes:max_cached_document_bytes in
      if not (matches (Json.hash bytes, String.length bytes))
      then Json.fail Corrupt_store "history index source corrupt";
      if not (String.Utf8.is_valid bytes)
      then Json.fail Invalid_argument "searchable text must be complete UTF-8";
      Some bytes)
    else (
      if not (matches (Blob.inspect source |> Disk.unwrap))
      then Json.fail Corrupt_store "history index source corrupt";
      History_text.validate source |> Disk.unwrap;
      None)
  in
  let destination = index_path t event in
  let copy () =
    if not (matches (Blob.copy source ~dst:destination |> Disk.unwrap))
    then Json.fail Corrupt_store "history index source changed during copy"
  in
  (match Eio.Path.kind ~follow:false destination with
   | `Regular_file ->
     if not (matches (Blob.inspect destination |> Disk.unwrap))
     then (
       Eio.Path.unlink destination;
       copy ())
   | `Not_found -> copy ()
   | _ -> Json.fail Corrupt_store "history index path unsafe");
  Option.iter bytes ~f:(fun bytes ->
    Hashtbl.set t.texts ~key:reference.digest ~data:bytes;
    t.text_bytes <- t.text_bytes + String.length bytes)
;;

let rebuild t capture =
  Disk.protect (fun () ->
    Disk.ensure_directory (path t ".local");
    Disk.ensure_directory (path t ".local/history-index");
    if not (finished t capture)
    then (
      List.iter (all_events capture) ~f:(fun event ->
        let identity = Session_event.identity_hash event in
        if not (Set.mem t.indexed identity)
        then (
          Option.iter (Session_event.searchable_text event) ~f:(validate_document t event);
          t.indexed <- Set.add t.indexed identity));
      t.finished_head <- Some (Session_store.Capture.head capture)))
;;

let snippet bytes offset =
  let start = Int.max 0 (offset - 80) in
  let rec boundary pos =
    if pos < String.length bytes && Char.to_int bytes.[pos] land 0xc0 = 0x80
    then boundary (pos + 1)
    else pos
  in
  let start = boundary start in
  let selected = Query_budget.prefix (String.drop_prefix bytes start) ~max_bytes:512 in
  (* Stream chunks may end inside a scalar. A short snippet does not pass through
     the byte-cap boundary logic, so explicitly omit its incomplete final scalar. *)
  let complete_bytes =
    Uutf.String.fold_utf_8
      (fun complete_bytes offset -> function
         | `Uchar _ -> complete_bytes
         | `Malformed _ -> Int.min complete_bytes offset)
      (String.length selected)
      selected
  in
  String.prefix selected complete_bytes
;;

let find_on_disk t event ~size ~pattern ~text =
  let overlap = String.length text + 512 in
  let found = ref None in
  Eio.Path.with_open_in (index_path t event) (fun file ->
    let buffer = Cstruct.create (Int.clamp_exn size ~min:1 ~max:(256 * 1024)) in
    let rec scan tail offset =
      let count =
        try Eio.Flow.single_read file buffer with
        | End_of_file -> 0
      in
      if count > 0
      then (
        let bytes = tail ^ Cstruct.to_string (Cstruct.sub buffer 0 count) in
        match String.Search_pattern.index pattern ~in_:bytes with
        | Some local ->
          found := Some (offset - String.length tail + local, snippet bytes local)
        | None ->
          scan
            (String.suffix bytes (Int.min overlap (String.length bytes)))
            (offset + count))
    in
    scan "" 0);
  !found
;;

let find t event (reference : Session_event.Blob_ref.t) ~pattern ~text =
  match Hashtbl.find t.texts reference.digest with
  | Some bytes ->
    Option.map (String.Search_pattern.index pattern ~in_:bytes) ~f:(fun local ->
      local, snippet bytes local)
  | None -> find_on_disk t event ~size:reference.size_bytes ~pattern ~text
;;

let search t capture ~text ?session ?kinds ?after ~limit ~max_bytes () =
  Disk.protect (fun () ->
    ignore (Json.canonical (Json.string text) : string);
    if
      String.is_empty text
      || String.length text > 256
      || limit < 1
      || limit > 100
      || max_bytes < 4096
      || max_bytes > 1024 * 1024
    then Json.fail Invalid_argument "invalid history search text/limit/budget";
    let pattern = String.Search_pattern.create ~case_sensitive:false text in
    Option.iter session ~f:(fun id ->
      if not (Session_store.Capture.has_session capture id)
      then Json.fail Not_found "session not found");
    Option.iter after ~f:(fun ref_ ->
      ignore (Session_store.Capture.event capture ref_ |> Disk.unwrap : Session_event.t));
    let events =
      match session with
      | None -> all_events capture
      | Some session -> Session_store.Capture.events capture ~session
    in
    let filtered =
      match kinds with
      | None -> events
      | Some kinds ->
        List.filter events ~f:(fun event ->
          List.mem kinds (Session_event.kind event) ~equal:String.equal)
    in
    let unsearchable =
      List.count filtered ~f:(fun event ->
        Option.is_none (Session_event.searchable_text event))
    in
    let missing =
      if finished t capture
      then 0
      else
        List.count filtered ~f:(fun event ->
          not (Set.mem t.indexed (Session_event.identity_hash event)))
    in
    let coverage =
      List.map (Session_store.Capture.sessions capture) ~f:(fun metadata ->
        let id = Session.id metadata in
        let rec contiguous through = function
          | event :: rest when Set.mem t.indexed (Session_event.identity_hash event) ->
            contiguous (Session_event.ref_ event).sequence rest
          | [] | _ :: _ -> through
        in
        Json.obj
          [ "session_id", Session_id.jsonaf_of_t id
          ; ( "committed_through"
            , Json.int (Session_store.Capture.upper_bound capture ~session:id) )
          ; ( "indexed_through"
            , Json.int
                (if finished t capture
                 then Session_store.Capture.upper_bound capture ~session:id
                 else contiguous 0 (Session_store.Capture.events capture ~session:id)) )
          ])
    in
    let candidates =
      List.filter filtered ~f:(fun event ->
        Option.value_map after ~default:true ~f:(fun ref_ ->
          Session.Event_ref.compare (Session_event.ref_ event) ref_ > 0))
    in
    let captured = Session_store.Capture.to_json capture in
    let render items next has_more omitted =
      Json.obj
        [ "capture", captured
        ; "items", `Array items
        ; ( "next"
          , if missing > 0 || not has_more
            then `Null
            else Option.value_map next ~default:`Null ~f:Session.Event_ref.to_json )
        ; ("restart_after_indexing", if missing > 0 then `True else `False)
        ; ("has_more", if has_more then `True else `False)
        ; "coverage", `Array coverage
        ; ("index_complete", if missing = 0 then `True else `False)
        ; "unindexed_events", Json.int missing
        ; "unsearchable_events", Json.int unsearchable
        ; "omitted_for_budget", Json.int omitted
        ]
    in
    let empty_size = Api_response.encoded_size History (render [] None true 0) in
    let rec scan acc count item_bytes last = function
      | [] -> render (List.rev acc) last false 0
      | event :: rest ->
        if count >= limit
        then render (List.rev acc) last true 0
        else (
          let ref_ = Session_event.ref_ event in
          if not (Set.mem t.indexed (Session_event.identity_hash event))
          then scan acc count item_bytes (Some ref_) rest
          else (
            match Session_event.searchable_text event with
            | None -> scan acc count item_bytes (Some ref_) rest
            | Some reference ->
              (match find t event reference ~pattern ~text with
               | None -> scan acc count item_bytes (Some ref_) rest
               | Some (byte_offset, snippet) ->
                 let item =
                   Json.obj
                     [ ( "event_ref"
                       , Api_codec.encode History_wire.event_ref ref_ |> Disk.unwrap )
                     ; "kind", Json.string (Session_event.kind event)
                     ; "role", Json.string (Session_event.role event)
                     ; "byte_offset", Json.int byte_offset
                     ; "snippet", Json.string snippet
                     ]
                 in
                 let total =
                   item_bytes
                   + String.length (Json.canonical item)
                   + Bool.to_int (count > 0)
                 in
                 let cursor_bytes =
                   if missing > 0
                   then 0
                   else
                     String.length (Json.canonical (Session.Event_ref.to_json ref_)) - 4
                 in
                 if empty_size + total + cursor_bytes > max_bytes
                 then
                   if count = 0
                   then Json.fail Blocked "history search metadata exceeds budget"
                   else render (List.rev acc) last true 1
                 else scan (item :: acc) (count + 1) total (Some ref_) rest)))
    in
    let result = scan [] 0 0 after candidates in
    if Api_response.encoded_size History result > max_bytes
    then Json.fail Blocked "history coverage exceeds search budget";
    result)
;;
