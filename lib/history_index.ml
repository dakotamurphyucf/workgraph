open Core

let max_cached_document_bytes = 32 * 1024
let max_cached_documents = 16_384
let max_cached_text_bytes = 16 * 1024 * 1024
let max_filters = 32_768
let max_miss_prefixes = 256
let max_disk_matches = 128

module Trigrams = struct
  let bytes = 256

  let iter_bits text ~f =
    let gram = ref 0 in
    String.iteri text ~f:(fun offset char ->
      (* This is the same ASCII folding used by String.Search_pattern. Each
         literal hit must contain every consecutive folded three-byte window. *)
      gram := (!gram lsl 8) lor Char.to_int (Char.lowercase char) land 0xff_ffff;
      if offset >= 2 then f (((!gram * 0x9e37_79b1) lsr 21) land ((8 * bytes) - 1)))
  ;;

  let create text =
    let filter = Bytes.make bytes '\x00' in
    iter_bits text ~f:(fun bit ->
      let index = bit lsr 3 in
      let mask = 1 lsl (bit land 7) in
      Bytes.set
        filter
        index
        (Char.of_int_exn (Char.to_int (Bytes.get filter index) lor mask)));
    Bytes.to_string filter
  ;;

  let query text =
    let bits = ref [] in
    iter_bits text ~f:(fun bit -> bits := (bit lsr 3, 1 lsl (bit land 7)) :: !bits);
    !bits
  ;;

  let may_contain filter bits =
    List.for_all bits ~f:(fun (index, mask) -> Char.to_int filter.[index] land mask <> 0)
  ;;
end

module Session_index = struct
  type t =
    { mutable through : int
    ; mutable unsearchable : int Int.Map.t
    ; unsearchable_by_kind : int Int.Map.t String.Table.t
    }

  let create () =
    { through = 0
    ; unsearchable = Int.Map.empty
    ; unsearchable_by_kind = String.Table.create ()
    }
  ;;

  let record t event =
    let sequence = (Session_event.ref_ event).sequence in
    if Option.is_none (Session_event.searchable_text event)
    then (
      let add counts =
        let count = Option.value_map (Map.max_elt counts) ~default:0 ~f:snd in
        Map.add_exn counts ~key:sequence ~data:(count + 1)
      in
      t.unsearchable <- add t.unsearchable;
      Hashtbl.update t.unsearchable_by_kind (Session_event.kind event) ~f:(fun counts ->
        add (Option.value counts ~default:Int.Map.empty)));
    t.through <- sequence
  ;;

  let unsearchable t ~through ~kinds =
    let count counts =
      Option.value_map
        (Map.closest_key counts `Less_or_equal_to through)
        ~default:0
        ~f:snd
    in
    match kinds with
    | None -> count t.unsearchable
    | Some kinds ->
      Set.fold kinds ~init:0 ~f:(fun total kind ->
        total
        + Option.value_map (Hashtbl.find t.unsearchable_by_kind kind) ~default:0 ~f:count)
  ;;
end

module Miss_key = struct
  type t = string * string [@@deriving compare, hash, sexp_of]
end

module Miss_prefixes = Hash_queue.Make (Miss_key)

type t =
  { directory : Eio.Fs.dir_ty Eio.Path.t
  ; mutable sessions : Session_index.t Session_id.Map.t
  ; texts : string String.Table.t
  ; mutable text_bytes : int
  ; filters : string String.Table.t
  ; miss_prefixes : int ref Miss_prefixes.t
  ; mutable last_advanced_session : Session_id.t option
  }

let create ~fs ~root =
  { directory = Eio.Path.(fs / root)
  ; sessions = Session_id.Map.empty
  ; texts = String.Table.create ()
  ; text_bytes = 0
  ; filters = String.Table.create ()
  ; miss_prefixes = Miss_prefixes.create ()
  ; last_advanced_session = None
  }
;;

let matches (reference : Session_event.Blob_ref.t) (digest, size) =
  String.equal digest reference.digest && size = reference.size_bytes
;;

let cache_document t capture (reference : Session_event.Blob_ref.t) =
  let cache_filter = Hashtbl.length t.filters < max_filters in
  let cache_text =
    Hashtbl.length t.texts < max_cached_documents
    && t.text_bytes + reference.size_bytes <= max_cached_text_bytes
  in
  (* Admission and recovery already validate the authoritative blobs. Read here
     only when verified bytes can seed a cache. Overflow is verified during its
     exact streaming scan, which also supplies the match and snippet. *)
  if
    reference.size_bytes <= max_cached_document_bytes
    && (cache_filter || cache_text)
    && not (Hashtbl.mem t.texts reference.digest || Hashtbl.mem t.filters reference.digest)
  then (
    let source = Session_store.Capture.blob capture reference |> Disk.unwrap in
    let digest, size, bytes =
      File_content.Location.inspect_range
        source
        ~root:t.directory
        ~max_bytes:max_cached_document_bytes
        ~expected_size:reference.size_bytes
        ~offset:0
        ~length:reference.size_bytes
      |> Disk.unwrap
    in
    if not (matches reference (digest, size))
    then Json.fail Corrupt_store "history search source corrupt";
    if cache_filter
    then Hashtbl.set t.filters ~key:reference.digest ~data:(Trigrams.create bytes);
    if cache_text
    then (
      Hashtbl.set t.texts ~key:reference.digest ~data:bytes;
      t.text_bytes <- t.text_bytes + String.length bytes))
;;

type progress =
  | Complete
  | Incomplete

let advance t capture ?session ?(include_cold = false) ~max_events () =
  Disk.protect (fun () ->
    if max_events < 1
    then Json.fail Invalid_argument "history indexing budget must be positive";
    let selected =
      match session with
      | Some id ->
        if not (Session_store.Capture.has_session capture id)
        then Json.fail Not_found "session not found";
        [ id ]
      | None ->
        let all = Session_store.Capture.sessions capture |> List.map ~f:Session.id in
        (match t.last_advanced_session with
         | None -> all
         | Some last ->
           let earlier, later =
             List.split_while all ~f:(fun id -> Session_id.compare id last <= 0)
           in
           later @ earlier)
    in
    let cold = Session_store.Capture.cold_sessions capture in
    let selected =
      if include_cold
      then selected
      else List.filter selected ~f:(fun id -> not (Set.mem cold id))
    in
    let rec scan remaining = function
      | [] -> Complete
      | id :: rest ->
        let through = Session_store.Capture.upper_bound capture ~session:id in
        let existing = Map.find t.sessions id in
        let indexed =
          Option.value_map existing ~default:0 ~f:(fun index ->
            index.Session_index.through)
        in
        if indexed >= through
        then scan remaining rest
        else if remaining = 0
        then Incomplete
        else (
          let index =
            match existing with
            | Some index -> index
            | None ->
              let index = Session_index.create () in
              t.sessions <- Map.add_exn t.sessions ~key:id ~data:index;
              index
          in
          let count = Int.min remaining (through - indexed) in
          Session_store.Capture.events_between
            capture
            ~session:id
            ~after:indexed
            ~through:(indexed + count)
          |> Sequence.iter ~f:(fun event ->
            if not (Set.mem cold id)
            then
              Option.iter
                (Session_event.searchable_text event)
                ~f:(cache_document t capture);
            Session_index.record index event);
          if Option.is_none session then t.last_advanced_session <- Some id;
          if index.through < through then Incomplete else scan (remaining - count) rest)
    in
    scan max_events selected)
;;

let rebuild t capture =
  Result.map (advance t capture ~max_events:Int.max_value ()) ~f:(function
    | Complete -> ()
    | Incomplete -> assert false)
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

let find_on_disk t capture (reference : Session_event.Blob_ref.t) ~pattern ~text =
  let overlap = String.length text + 512 in
  let found = ref None in
  let tail = ref "" in
  let source = Session_store.Capture.blob capture reference |> Disk.unwrap in
  let digest_size =
    File_content.Location.inspect_chunks
      source
      ~root:t.directory
      ~max_bytes:(Int.max 1 reference.size_bytes)
      ~f:(fun offset chunk ->
        if Option.is_none !found
        then (
          let bytes = !tail ^ Cstruct.to_string chunk in
          match String.Search_pattern.index pattern ~in_:bytes with
          | Some local ->
            found := Some (offset - String.length !tail + local, snippet bytes local)
          | None -> tail := String.suffix bytes (Int.min overlap (String.length bytes))))
    |> Disk.unwrap
  in
  if not (matches reference digest_size)
  then Json.fail Corrupt_store "history search source corrupt";
  !found
;;

let find_verified t capture reference ~pattern ~text ~disk_matches =
  let disk_matches = Lazy.force disk_matches in
  match Hashtbl.find disk_matches reference.Session_event.Blob_ref.digest with
  | Some match_ -> match_
  | None ->
    let match_ = find_on_disk t capture reference ~pattern ~text in
    if Hashtbl.length disk_matches < max_disk_matches
    then Hashtbl.set disk_matches ~key:reference.digest ~data:match_;
    match_
;;

let find
      t
      capture
      (reference : Session_event.Blob_ref.t)
      ~pattern
      ~text
      ~trigrams
      ~disk_matches
  =
  if
    (not (List.is_empty trigrams))
    && Option.exists (Hashtbl.find t.filters reference.digest) ~f:(fun filter ->
      not (Trigrams.may_contain filter trigrams))
  then None
  else (
    match Hashtbl.find t.texts reference.digest with
    | Some bytes ->
      Option.map (String.Search_pattern.index pattern ~in_:bytes) ~f:(fun local ->
        local, snippet bytes local)
    | None -> find_verified t capture reference ~pattern ~text ~disk_matches)
;;

let miss_prefix t ~session ~text =
  let key = Session_id.to_string session, text in
  match Miss_prefixes.lookup_and_move_to_back t.miss_prefixes key with
  | Some prefix -> prefix
  | None ->
    if Miss_prefixes.length t.miss_prefixes >= max_miss_prefixes
    then ignore (Miss_prefixes.dequeue_front_exn t.miss_prefixes : int ref);
    let prefix = ref 0 in
    Miss_prefixes.enqueue_back_exn t.miss_prefixes key prefix;
    prefix
;;

module Scope = struct
  type t =
    { session : Session_id.t
    ; through : int
    ; indexed_through : int
    ; index : Session_index.t option
    }

  let create capture indexes metadata =
    let session = Session.id metadata in
    let through = Session_store.Capture.upper_bound capture ~session in
    let index = Map.find indexes session in
    let indexed_through =
      Option.value_map index ~default:0 ~f:(fun index ->
        Int.min through index.Session_index.through)
    in
    { session; through; indexed_through; index }
  ;;

  let to_json t =
    Json.obj
      [ "session_id", Session_id.jsonaf_of_t t.session
      ; "committed_through", Json.int t.through
      ; "indexed_through", Json.int t.indexed_through
      ]
  ;;

  let counts t capture ~kinds ~selected =
    let unsearchable =
      Option.value_map t.index ~default:0 ~f:(fun index ->
        Session_index.unsearchable index ~through:t.indexed_through ~kinds)
    in
    Session_store.Capture.events_between
      capture
      ~session:t.session
      ~after:t.indexed_through
      ~through:t.through
    |> Sequence.filter ~f:selected
    |> Sequence.fold ~init:(0, unsearchable) ~f:(fun (missing, unsearchable) event ->
      ( missing + 1
      , unsearchable + Bool.to_int (Option.is_none (Session_event.searchable_text event))
      ))
  ;;

  let after t = function
    | None -> 0
    | Some (ref_ : Session.Event_ref.t) ->
      let order = Session_id.compare t.session ref_.session in
      if order < 0 then t.through else if order = 0 then ref_.sequence else 0
  ;;
end

let search
      t
      capture
      ~text
      ?session
      ?kinds
      ?after
      ?(include_cold = false)
      ~limit
      ~max_bytes
      ()
  =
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
    let text = String.lowercase text in
    let pattern = String.Search_pattern.create ~case_sensitive:false text in
    let trigrams = Trigrams.query text in
    let disk_matches = lazy (String.Table.create ()) in
    let kinds = Option.map kinds ~f:String.Set.of_list in
    let selected event =
      Option.for_all kinds ~f:(fun kinds -> Set.mem kinds (Session_event.kind event))
    in
    Option.iter session ~f:(fun id ->
      if not (Session_store.Capture.has_session capture id)
      then Json.fail Not_found "session not found");
    Option.iter after ~f:(fun ref_ ->
      ignore (Session_store.Capture.event capture ref_ |> Disk.unwrap : Session_event.t));
    let cold = Session_store.Capture.cold_sessions capture in
    let selected_session id = Option.for_all session ~f:(Session_id.equal id) in
    let cold_coverage =
      let selected = Set.filter cold ~f:selected_session in
      if Set.is_empty selected
      then []
      else (
        let sessions, events =
          if include_cold
          then 0, 0
          else
            ( Set.length selected
            , Set.fold selected ~init:0 ~f:(fun sum session ->
                sum + Session_store.Capture.upper_bound capture ~session) )
        in
        [ ( "cold_coverage"
          , Json.obj
              [ ("included", if include_cold then `True else `False)
              ; "omitted_sessions", Json.int sessions
              ; "omitted_events", Json.int events
              ] )
        ])
    in
    let scopes =
      List.map
        (Session_store.Capture.sessions capture)
        ~f:(Scope.create capture t.sessions)
      |> List.filter ~f:(fun scope ->
        include_cold || not (Set.mem cold scope.Scope.session))
    in
    let coverage = List.map scopes ~f:Scope.to_json in
    let scopes =
      List.filter scopes ~f:(fun scope -> selected_session scope.Scope.session)
    in
    let missing, unsearchable =
      List.fold scopes ~init:(0, 0) ~f:(fun (missing, unsearchable) scope ->
        let scope_missing, scope_unsearchable =
          Scope.counts scope capture ~kinds ~selected
        in
        missing + scope_missing, unsearchable + scope_unsearchable)
    in
    let captured = Session_store.Capture.to_json capture in
    let render items next has_more omitted =
      Json.obj
        (cold_coverage
         @ [ "capture", captured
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
           ])
    in
    let empty_size = Api_response.encoded_size History (render [] None true 0) in
    let cursor_bytes ref_ =
      if missing > 0
      then 0
      else String.length (Json.canonical (Session.Event_ref.to_json ref_)) - 4
    in
    let render_page acc ~last ~item_bytes ~has_more ~omitted =
      let next =
        match has_more, last, acc with
        | true, Some scanned, (last_hit, _) :: _
          when empty_size + item_bytes + cursor_bytes scanned > max_bytes ->
          (* A later miss can have a longer reference than the last returned
             hit. That hit's cursor still fits and the skipped misses can be
             scanned again on the next page. *)
          Some last_hit
        | _ -> last
      in
      render (List.rev_map acc ~f:snd) next has_more omitted
    in
    let rec scan_scopes acc count item_bytes last = function
      | [] -> render_page acc ~last ~item_bytes ~has_more:false ~omitted:0
      | (scope : Scope.t) :: rest ->
        let is_cold = Set.mem cold scope.session in
        let prefix =
          if
            (not is_cold)
            && count = 0
            && Option.is_none after
            && Option.is_none kinds
            && scope.through > 0
          then Some (miss_prefix t ~session:scope.session ~text)
          else None
        in
        let first =
          Option.value_map prefix ~default:(Scope.after scope after) ~f:(fun through ->
            !through)
        in
        let candidates =
          Session_store.Capture.events_between
            capture
            ~session:scope.session
            ~after:first
            ~through:scope.indexed_through
          |> Sequence.filter ~f:selected
        in
        let rec scan_events acc count item_bytes last events =
          match Sequence.next events with
          | None ->
            if count = 0
            then
              Option.iter prefix ~f:(fun through ->
                through := Int.max !through scope.indexed_through);
            scan_scopes acc count item_bytes last rest
          | Some _ when count >= limit ->
            render_page acc ~last ~item_bytes ~has_more:true ~omitted:0
          | Some (event, events) ->
            let ref_ = Session_event.ref_ event in
            let hit =
              Option.bind (Session_event.searchable_text event) ~f:(fun reference ->
                if is_cold
                then find_verified t capture reference ~pattern ~text ~disk_matches
                else find t capture reference ~pattern ~text ~trigrams ~disk_matches)
            in
            (match hit with
             | None -> scan_events acc count item_bytes (Some ref_) events
             | Some (byte_offset, snippet) ->
               if count = 0
               then
                 Option.iter prefix ~f:(fun through ->
                   through := Int.max !through (ref_.sequence - 1));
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
                 item_bytes + String.length (Json.canonical item) + Bool.to_int (count > 0)
               in
               if empty_size + total + cursor_bytes ref_ > max_bytes
               then
                 if count = 0
                 then Json.fail Blocked "history search metadata exceeds budget"
                 else render_page acc ~last ~item_bytes ~has_more:true ~omitted:1
               else scan_events ((ref_, item) :: acc) (count + 1) total (Some ref_) events)
        in
        scan_events acc count item_bytes last candidates
    in
    let result = scan_scopes [] 0 0 after scopes in
    if Api_response.encoded_size History result > max_bytes
    then Json.fail Blocked "history coverage exceeds search budget";
    result)
;;
