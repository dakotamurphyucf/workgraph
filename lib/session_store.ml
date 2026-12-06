open Core

type session_state =
  { metadata : Session.t
  ; events : Session_event.t Int.Map.t
  ; by_client : Session_event.t String.Map.t
  ; upper_bound : int
  }

type inventory = (string * int) String.Map.t

let blob_name digest = "blobs/" ^ digest
let batch_name digest = "history/batches/" ^ digest ^ ".json"
let segment_marker = "history/journal.v1.json"
let segment_stem = "journal.v1."

let segment_basename number =
  if number = 0 then segment_stem ^ "wgs" else sprintf "%s%06d.wgs" segment_stem number
;;

let segment_name number = "history/" ^ segment_basename number
let segment_limit_bytes = 256 * 1024 * 1024

module Capture = struct
  type t =
    { workspace : Id.Workspace.t
    ; head : string option
    ; sequence : int
    ; sessions : session_state Session_id.Map.t
    ; files : inventory
    ; locations : File_content.Location.t String.Map.t
    ; redirects : File_content.Location.t String.Map.t Atomic.t
    ; cold_membership : Session_id.Set.t Atomic.t
    ; batches : (string * int) list Session_id.Map.t
    ; blob_owners : Session_id.Set.t String.Map.t
    ; segment_bytes : int String.Map.t
    ; cold_sessions : Session_id.Set.t
    ; cold_blobs : String.Set.t
    ; cold_commits : int
    ; cold_metadata_bytes : int
    ; metadata_bytes : int
    ; maximum_session_sequence : int
    ; recent : t list
    ; activity : Jsonaf.t list
    }

  let workspace t = t.workspace
  let head t = t.head
  let sequence t = t.sequence

  let recent_capture t head =
    let matches capture = Option.equal String.equal capture.head head in
    if matches t then Some t else List.find t.recent ~f:matches
  ;;

  (* The snapshots share persistent maps. Drop each predecessor's own history to
     bound the number of retained versions even after a long append stream. *)
  let remember t = { t with recent = [] } :: List.take t.recent 7

  let contains_head t head =
    match head with
    | None -> true
    | Some digest ->
      Option.equal String.equal t.head head || Map.mem t.files (batch_name digest)
  ;;

  let metadata_bytes t = t.metadata_bytes
  let hot_metadata_bytes t = t.metadata_bytes - t.cold_metadata_bytes
  let hot_commits t = t.sequence - t.cold_commits
  let cold_sessions t = Set.filter (Atomic.get t.cold_membership) ~f:(Map.mem t.sessions)

  let with_cold_counts t sessions =
    let commits, bytes =
      Set.fold sessions ~init:(0, 0) ~f:(fun totals session ->
        List.fold
          (Map.find_multi t.batches session)
          ~init:totals
          ~f:(fun (commits, bytes) (_, length) -> commits + 1, bytes + length))
    in
    let maximum_session_sequence =
      Map.fold t.sessions ~init:0 ~f:(fun ~key ~data maximum ->
        if Set.mem sessions key then maximum else Int.max maximum data.upper_bound)
    in
    { t with
      cold_sessions = Set.filter sessions ~f:(Map.mem t.sessions)
    ; cold_commits = commits
    ; cold_metadata_bytes = bytes
    ; maximum_session_sequence
    }
  ;;

  let file_count t = Map.length t.files
  let extent_count t = Map.length t.locations

  let head_bytes t =
    History_storage.Head.create ~workspace:t.workspace ~sequence:t.sequence ~digest:t.head
    |> Disk.unwrap
    |> History_storage.Head.to_json
    |> Json.canonical
  ;;

  let sessions t = Map.data t.sessions |> List.map ~f:(fun state -> state.metadata)

  let upper_bound t ~session =
    Option.value_map (Map.find t.sessions session) ~default:0 ~f:(fun state ->
      state.upper_bound)
  ;;

  let has_session t id = Map.mem t.sessions id
  let session t id = Option.map (Map.find t.sessions id) ~f:(fun state -> state.metadata)

  let events t ~session =
    Option.value_map (Map.find t.sessions session) ~default:[] ~f:(fun state ->
      Map.data state.events)
  ;;

  let event_at t ~session ~sequence =
    Option.bind (Map.find t.sessions session) ~f:(fun state ->
      Map.find state.events sequence)
  ;;

  let events_between t ~session ~after ~through =
    if after >= through
    then Sequence.empty
    else (
      match Map.find t.sessions session with
      | None -> Sequence.empty
      | Some state ->
        Map.to_sequence
          state.events
          ~keys_greater_or_equal_to:(after + 1)
          ~keys_less_or_equal_to:through
        |> Sequence.map ~f:snd)
  ;;

  let event t ref_ =
    match Map.find t.sessions ref_.Session.Event_ref.session with
    | None -> Error (Problem.create Not_found "session not found")
    | Some state ->
      (match Map.find state.events ref_.sequence with
       | None -> Error (Problem.create Not_found "event is outside committed capture")
       | Some event -> Ok event)
  ;;

  let portable_files t =
    Map.to_alist t.files |> List.map ~f:(fun (name, (digest, size)) -> name, digest, size)
  ;;

  let base_location t ~relative =
    if not (Map.mem t.files relative)
    then Error (Problem.create Not_found "file is outside immutable history capture")
    else (
      match Map.find t.locations relative with
      | Some location -> Ok location
      | None -> File_content.Location.loose ~relative)
  ;;

  let portable_file t ~relative =
    Result.map (base_location t ~relative) ~f:(fun location ->
      File_content.Location.redirected location ~lookup:(fun () ->
        Map.find (Atomic.get t.redirects) relative))
  ;;

  let blob t (ref_ : Session_event.Blob_ref.t) =
    let relative = blob_name ref_.digest in
    match Map.find t.files relative with
    | Some (digest, size) when String.equal digest ref_.digest && size = ref_.size_bytes
      -> portable_file t ~relative
    | None | Some _ ->
      Error (Problem.create Not_found "blob is outside immutable history capture")
  ;;

  let activity t = t.activity

  let to_json t =
    Json.obj
      [ "workspace_id", Id.Workspace.jsonaf_of_t t.workspace
      ; "head", Option.value_map t.head ~default:`Null ~f:Json.string
      ; "sequence", Json.int t.sequence
      ; ( "sessions"
        , `Array
            (List.map (Map.to_alist t.sessions) ~f:(fun (id, state) ->
               Json.obj
                 [ "session_id", Session_id.jsonaf_of_t id
                 ; "through", Json.int state.upper_bound
                 ])) )
      ]
  ;;
end

type commit_group =
  { capture : Capture.t
  ; receipts : (string * Jsonaf.t) String.Map.t
  ; batches_rev : (string * string) list
  }

type blob_source =
  | Inline of string
  | Existing
  | Planning_extent of File_content.Location.t

type staged_blob =
  { reference : Session_event.Blob_ref.t
  ; source : blob_source
  ; searchable : bool
  }

type buffered =
  { group : commit_group
  ; blobs : staged_blob String.Map.t
  ; native_blobs : int
  ; bytes : int
  ; members : int
  }

type seal =
  { length : int
  ; head : string
  }

type segment =
  { number : int
  ; identity : History_segment.identity
  ; end_offset : int
  ; seals_rev : seal list
  ; marker : string
  }

type buffered_flush =
  { fs : Eio.Fs.dir_ty Eio.Path.t
  ; root : string
  ; blob_installation : Eio.Mutex.t
  ; previous : Capture.t
  ; loose_head_bytes : string option
  ; loose_has_batches : bool
  ; segment : segment
  ; segment_limit_bytes : int
  ; pending : buffered
  }

type t =
  { fs : Eio.Fs.dir_ty Eio.Path.t
  ; root : string
  ; workspace : Id.Workspace.t
  ; capacity : Admission.Profile.t
  ; planning_blob_location : digest:string -> File_content.Location.t option
  ; blob_installation : Eio.Mutex.t
  ; segment_limit_bytes : int
  ; mutable current : Capture.t
  ; mutable receipts : (string * Jsonaf.t) String.Map.t
  ; mutable loose_head_bytes : string option
  ; mutable loose_has_batches : bool
  ; mutable segment : segment option
  ; mutable cold_catalog : History_cold_catalog.t option
  ; mutable fenced : bool
  ; mutable buffered : buffered option
  ; mutable flushing : buffered_flush option
  }

let path t relative = Eio.Path.(t.fs / t.root / relative)

let require_history_directories ~path ~loose_has_batches =
  Disk.require_directory (path "");
  Disk.require_directory (path "blobs");
  match Eio.Path.kind ~follow:false (path "history") with
  | `Not_found -> ()
  | `Directory ->
    (match Eio.Path.kind ~follow:false (path "history/batches") with
     | `Not_found when not loose_has_batches -> ()
     | _ -> Disk.require_directory (path "history/batches"))
  | _ -> Json.fail Corrupt_store "history must be real directory"
;;

let require_directories t =
  require_history_directories ~path:(path t) ~loose_has_batches:t.loose_has_batches
;;

let require_unfenced t =
  if t.fenced
  then
    Json.fail Outcome_unknown "history owner fenced; reopen workspace before proceeding"
;;

let require_history_head ~path ~expected =
  let actual =
    match Eio.Path.kind ~follow:false (path "history/HEAD.json") with
    | `Not_found -> None
    | `Regular_file -> Some (Disk.read (path "history/HEAD.json"))
    | _ -> Json.fail Conflict "history HEAD changed externally"
  in
  if not (Option.equal String.equal actual expected)
  then
    Json.fail
      Conflict
      "history HEAD changed externally; reopen before mutation or capture"
;;

let marker_bytes ~workspace ~loose_head_bytes ~seals_rev =
  let seals =
    match seals_rev with
    | [] -> []
    | _ ->
      [ ( "sealed_segments"
        , `Array
            (List.rev_map seals_rev ~f:(fun seal ->
               Json.obj [ "length", Json.int seal.length; "head", Json.string seal.head ]))
        )
      ]
  in
  Json.obj
    (seals
     @ [ "version", Json.string "1"
       ; "workspace_id", Id.Workspace.jsonaf_of_t workspace
       ; ( "base_head_hash"
         , Option.value_map loose_head_bytes ~default:`Null ~f:(fun bytes ->
             Json.string (Json.hash bytes)) )
       ])
  |> Json.canonical
;;

let require_marker path ~expected =
  if not (String.equal expected (Disk.read path))
  then Json.fail Corrupt_store "history segment marker differs from its journal base"
;;

let require_segment_end segment path =
  History_segment.check_end
    ~identity:segment.identity
    path
    ~expected_end:segment.end_offset
  |> Disk.unwrap
;;

let require_open t =
  require_unfenced t;
  (* A detached writer can grow the segment while its previous capture remains
     authoritative. It verifies the pinned inode and expected committed end. *)
  if Option.is_none t.flushing
  then (
    match
      Disk.protect (fun () ->
        require_directories t;
        require_history_head ~path:(path t) ~expected:t.loose_head_bytes;
        Option.iter t.segment ~f:(fun segment ->
          require_segment_end segment (path t (segment_name segment.number))))
    with
    | Ok () -> ()
    | Error error ->
      t.fenced <- true;
      raise (Json.Decode_error error))
;;

let check_digest digest =
  ignore
    (Disk.unwrap (Session_event.Blob_ref.create ~digest ~size_bytes:0)
     : Session_event.Blob_ref.t)
;;

let get_exn (capture : Capture.t) session =
  match Map.find capture.sessions session with
  | Some state -> state
  | None -> Json.fail Not_found "session not found"
;;

let validate_receipt ~key ~request_hash =
  check_digest request_hash;
  (match String.split key ~on:':' with
   | [ actor; mutation ] ->
     ignore (Id.Actor.of_string actor |> Disk.unwrap : Id.Actor.t);
     ignore (Id.Mutation.of_string mutation |> Disk.unwrap : Id.Mutation.t)
   | _ -> Json.fail Invalid_argument "history receipt requires actor:mutation");
  if
    String.is_empty key
    || String.length key > 256
    || not
         (String.for_all key ~f:(fun c ->
            Char.is_alphanum c || List.mem [ '_'; '-'; ':' ] c ~equal:Char.equal))
  then Json.fail Invalid_argument "invalid history receipt key"
;;

let find_receipt receipts ~key ~request_hash =
  match Map.find receipts key with
  | None -> None
  | Some (hash, response) ->
    if not (String.equal hash request_hash)
    then Json.fail Idempotency_conflict "history key reused with different request";
    Some response
;;

let lookup_receipt t ~key ~request_hash =
  Disk.protect (fun () ->
    require_open t;
    validate_receipt ~key ~request_hash;
    find_receipt t.receipts ~key ~request_hash)
;;

let blob_inventory event =
  List.map (Session_event.blob_references event) ~f:(fun ref_ ->
    blob_name ref_.digest, ref_.digest, ref_.size_bytes)
;;

let add_files files additions =
  List.fold additions ~init:files ~f:(fun files (name, digest, size) ->
    match Map.find files name with
    | None -> Map.set files ~key:name ~data:(digest, size)
    | Some (existing_digest, existing_size) ->
      if (not (String.equal digest existing_digest)) || size <> existing_size
      then Json.fail Corrupt_store "inconsistent history inventory";
      files)
;;

(* Retain decoded changes while walking the backwards hash chain. This releases
   the frozen event envelopes before applying the batches in chronological order. *)
type change =
  | Create of Session.t
  | Archive of Session_id.t
  | Append of Session_id.t * int64 option * Session_event.t list

let decode_change json =
  match Json.text (Json.field json "kind") with
  | "create" -> Create (Session.of_json (Json.field json "session") |> Disk.unwrap)
  | "archive" -> Archive (Session_id.t_of_jsonaf (Json.field json "session_id"))
  | "append" ->
    let timestamp =
      match Json.field json "committed_at_unix_ms" with
      | `Null -> None
      | value -> Some (Json.integer64 value)
    in
    Append
      ( Session_id.t_of_jsonaf (Json.field json "session_id")
      , timestamp
      , List.map
          (Json.list (Json.field json "events"))
          ~f:(fun event -> Session_event.of_json event |> Disk.unwrap) )
  | _ -> Json.fail Unsupported_version "unsupported history change kind"
;;

let apply capture = function
  | Create metadata ->
    if not (Id.Workspace.equal capture.Capture.workspace (Session.workspace metadata))
    then Json.fail Corrupt_store "session belongs to another workspace";
    if
      Session.archived metadata
      || Option.is_some (Session.last_event_at_unix_ms metadata)
      || Map.mem capture.sessions (Session.id metadata)
    then Json.fail Corrupt_store "duplicate or archived session create";
    Option.iter (Session.parent metadata) ~f:(fun ref_ ->
      ignore (Disk.unwrap (Capture.event capture ref_) : Session_event.t));
    { capture with
      sessions =
        Map.add_exn
          capture.sessions
          ~key:(Session.id metadata)
          ~data:
            { metadata
            ; events = Int.Map.empty
            ; by_client = String.Map.empty
            ; upper_bound = 0
            }
    }
  | Archive id ->
    let state =
      match Map.find capture.sessions id with
      | Some state -> state
      | None -> Json.fail Corrupt_store "archive session missing"
    in
    { capture with
      sessions =
        Map.set
          capture.sessions
          ~key:id
          ~data:{ state with metadata = Session.archive state.metadata }
    }
  | Append (id, timestamp, events) ->
    let state =
      match Map.find capture.sessions id with
      | Some state -> state
      | None -> Json.fail Corrupt_store "append session missing"
    in
    if Session.archived state.metadata
    then Json.fail Corrupt_store "append to archived session";
    let metadata =
      Session.with_last_event_at_unix_ms state.metadata timestamp |> Disk.unwrap
    in
    let state = if List.is_empty events then state else { state with metadata } in
    let state =
      List.fold events ~init:state ~f:(fun state event ->
        let ref_ = Session_event.ref_ event in
        if
          (not (Session_id.equal ref_.session id))
          || ref_.sequence <> state.upper_bound + 1
          || Map.mem state.by_client (Session_event.client_id event)
        then Json.fail Corrupt_store "history event sequence/client identity inconsistent";
        { state with
          events = Map.add_exn state.events ~key:ref_.sequence ~data:event
        ; upper_bound = ref_.sequence
        ; by_client =
            Map.add_exn state.by_client ~key:(Session_event.client_id event) ~data:event
        })
    in
    let objects = List.concat_map events ~f:blob_inventory in
    let blob_owners =
      List.fold objects ~init:capture.blob_owners ~f:(fun blob_owners (_, digest, _) ->
        Map.update blob_owners digest ~f:(function
          | None -> Session_id.Set.singleton id
          | Some owners -> Set.add owners id))
    in
    { capture with
      sessions = Map.set capture.sessions ~key:id ~data:state
    ; maximum_session_sequence =
        Int.max capture.maximum_session_sequence state.upper_bound
    ; files = add_files capture.files objects
    ; blob_owners
    }
;;

let validate_response capture ~change ~response =
  let validate_metadata id =
    let state = Map.find_exn capture.Capture.sessions id in
    if
      not
        (String.equal
           (Json.canonical (Json.field response "session"))
           (Json.canonical (Session.to_json state.metadata)))
    then Json.fail Corrupt_store "history receipt metadata differs from committed state"
  in
  match change with
  | Create session -> validate_metadata (Session.id session)
  | Archive id -> validate_metadata id
  | Append (id, _, events) ->
    let through = Capture.upper_bound capture ~session:id in
    if Json.integer (Json.field response "through") <> through
    then Json.fail Corrupt_store "history receipt watermark differs from committed state";
    let refs =
      Json.list (Json.field response "events")
      |> List.map ~f:(fun json -> Session.Event_ref.of_json json |> Disk.unwrap)
    in
    let sequences =
      List.fold refs ~init:Int.Set.empty ~f:(fun seen reference ->
        if not (Session_id.equal reference.session id)
        then Json.fail Corrupt_store "receipt session mismatch";
        ignore (Capture.event capture reference |> Disk.unwrap : Session_event.t);
        Set.add seen reference.sequence)
    in
    List.iter events ~f:(fun event ->
      if not (Set.mem sequences (Session_event.ref_ event).sequence)
      then Json.fail Corrupt_store "history receipt omits a newly committed event")
;;

let audit capture ~change ~key ~sequence ~digest ~length =
  let actor =
    match String.lsplit2 key ~on:':' with
    | Some (actor, _) -> Id.Actor.of_string actor |> Disk.unwrap
    | None -> Json.fail Corrupt_store "history receipt lacks actor prefix"
  in
  let kind, id, fields =
    match change with
    | Create metadata -> "Session_created", Session.id metadata, []
    | Archive id -> "Session_archived", id, []
    | Append (id, _, events) ->
      let sequences =
        List.map events ~f:(fun event -> (Session_event.ref_ event).sequence)
      in
      ( "Session_appended"
      , id
      , [ "appended_events", Json.int (List.length events)
        ; ( "first_sequence"
          , Option.value_map (List.hd sequences) ~default:`Null ~f:Json.int )
        ; ( "last_sequence"
          , Option.value_map (List.last sequences) ~default:`Null ~f:Json.int )
        ; "through", Json.int (Capture.upper_bound capture ~session:id)
        ] )
  in
  let state = Map.find_exn capture.Capture.sessions id in
  let entry =
    Json.obj
      [ "revision", Json.int sequence
      ; "batch_digest", Json.string digest
      ; "actor", Id.Actor.jsonaf_of_t actor
      ; "timestamp", Json.string ""
      ; ( "targets"
        , `Array (List.map (Session.scopes state.metadata) ~f:Entity_ref.jsonaf_of_t) )
      ; ( "changes"
        , `Array
            [ `Array
                [ Json.string kind
                ; Json.obj (("session_id", Session_id.jsonaf_of_t id) :: fields)
                ]
            ] )
      ]
  in
  { capture with
    activity = entry :: capture.activity
  ; batches = Map.add_multi capture.batches ~key:id ~data:(digest, length)
  }
;;

let empty workspace =
  { Capture.workspace
  ; head = None
  ; sequence = 0
  ; sessions = Session_id.Map.empty
  ; files = String.Map.empty
  ; locations = String.Map.empty
  ; redirects = Atomic.make String.Map.empty
  ; cold_membership = Atomic.make Session_id.Set.empty
  ; batches = Session_id.Map.empty
  ; blob_owners = String.Map.empty
  ; segment_bytes = String.Map.empty
  ; cold_sessions = Session_id.Set.empty
  ; cold_blobs = String.Set.empty
  ; cold_commits = 0
  ; cold_metadata_bytes = 0
  ; recent = []
  ; metadata_bytes = 0
  ; maximum_session_sequence = 0
  ; activity = []
  }
;;

let parse_head workspace bytes =
  let head =
    Json.parse bytes |> Disk.unwrap |> History_storage.Head.of_json |> Disk.unwrap
  in
  if not (Id.Workspace.equal workspace (History_storage.Head.workspace head))
  then Json.fail Corrupt_store "history HEAD workspace mismatch";
  History_storage.Head.sequence head, History_storage.Head.digest head
;;

type replay_batch =
  { digest : string
  ; length : int
  ; sequence : int
  ; previous : string option
  ; key : string
  ; request_hash : string
  ; response : Jsonaf.t
  ; change : change
  }

let max_batch_bytes = 4 * 1024 * 1024

let verify_identity ~digest ~size_bytes (actual_digest, actual_size) =
  if (not (String.equal actual_digest digest)) || actual_size <> size_bytes
  then Json.fail Corrupt_store "history object identity differs from its capture"
;;

let read_location location ~root ~max_bytes =
  let buffer = Buffer.create 4096 in
  let digest, size =
    File_content.Location.inspect_chunks location ~root ~max_bytes ~f:(fun _ bytes ->
      Buffer.add_string buffer (Cstruct.to_string bytes))
    |> Disk.unwrap
  in
  digest, size, Buffer.contents buffer
;;

let decode_batch ~workspace ~digest ~length json =
  check_digest digest;
  if length > max_batch_bytes then Json.fail Corrupt_store "history batch exceeds 4 MiB";
  let json =
    History_storage.Batch.of_json json |> Disk.unwrap |> History_storage.Batch.to_json
  in
  if
    not
      (Id.Workspace.equal
         workspace
         (Id.Workspace.t_of_jsonaf (Json.field json "workspace_id")))
  then Json.fail Corrupt_store "history batch workspace mismatch";
  { digest
  ; length
  ; sequence = Json.integer (Json.field json "sequence")
  ; previous =
      (match Json.field json "previous" with
       | `Null -> None
       | value -> Some (Json.text value))
  ; key = Json.text (Json.field json "key")
  ; request_hash = Json.text (Json.field json "request_hash")
  ; response = Json.field json "response"
  ; change = decode_change (Json.field json "change")
  }
;;

let replay_batch (capture, receipts) (batch : replay_batch) =
  if
    batch.sequence <> Capture.sequence capture + 1
    || batch.sequence > Admission.Limit.ceiling History_commits
    || not (Option.equal String.equal batch.previous (Capture.head capture))
  then Json.fail Corrupt_store "history chain identity mismatch";
  validate_receipt ~key:batch.key ~request_hash:batch.request_hash;
  if Map.mem receipts batch.key then Json.fail Corrupt_store "duplicate history receipt";
  let metadata_bytes = capture.metadata_bytes + batch.length in
  if metadata_bytes > Admission.Limit.ceiling History_batch_bytes
  then Json.fail Corrupt_store "history metadata exceeds storage safety ceiling";
  let recent = Capture.remember capture in
  let capture = apply capture batch.change in
  validate_response capture ~change:batch.change ~response:batch.response;
  let capture =
    audit
      capture
      ~change:batch.change
      ~key:batch.key
      ~sequence:batch.sequence
      ~digest:batch.digest
      ~length:batch.length
  in
  ( { capture with
      head = Some batch.digest
    ; recent
    ; sequence = batch.sequence
    ; files =
        add_files capture.files [ batch_name batch.digest, batch.digest, batch.length ]
    ; metadata_bytes
    }
  , Map.add_exn receipts ~key:batch.key ~data:(batch.request_hash, batch.response) )
;;

let validate_capture_objects ?frame_text ~root (capture : Capture.t) =
  let checked_text = Option.value_or_thunk frame_text ~default:String.Hash_set.create in
  Map.iter capture.sessions ~f:(fun state ->
    Map.iter state.events ~f:(fun event ->
      Option.iter (Session_event.searchable_text event) ~f:(fun ref_ ->
        if
          not
            (Set.mem capture.cold_blobs ref_.digest
             || Hash_set.mem checked_text ref_.digest)
        then (
          let location = Capture.blob capture ref_ |> Disk.unwrap in
          History_text.inspect_location location ~root
          |> Disk.unwrap
          |> verify_identity ~digest:ref_.digest ~size_bytes:ref_.size_bytes;
          Hash_set.add checked_text ref_.digest))));
  Map.iteri capture.files ~f:(fun ~key:name ~data:(digest, size_bytes) ->
    if
      String.is_prefix name ~prefix:"blobs/"
      && (not (Set.mem capture.cold_blobs digest))
      && (not
            (Option.is_some frame_text
             && Option.value_map
                  (Map.find capture.locations name)
                  ~default:false
                  ~f:(fun location ->
                    Option.value_map
                      (File_content.Location.relative location)
                      ~default:false
                      ~f:(fun relative -> not (String.equal relative name)))))
      && not (Hash_set.mem checked_text digest)
    then (
      let location = Capture.portable_file capture ~relative:name |> Disk.unwrap in
      File_content.Location.inspect location ~root ~max_bytes:Resource.max_blob_bytes
      |> Disk.unwrap
      |> verify_identity ~digest ~size_bytes))
;;

let recover ~root ~workspace ~sequence ~head ?from () =
  let read_batch digest =
    let relative = batch_name digest in
    let location =
      match from with
      | Some capture -> Capture.portable_file capture ~relative |> Disk.unwrap
      | None -> File_content.Location.loose ~relative |> Disk.unwrap
    in
    let actual, length, bytes = read_location location ~root ~max_bytes:max_batch_bytes in
    if not (String.equal digest actual)
    then Json.fail Corrupt_store "history batch hash mismatch";
    decode_batch ~workspace ~digest ~length (Json.parse bytes |> Disk.unwrap)
  in
  let rec collect sequence head batches bytes_seen =
    if sequence = 0
    then (
      if Option.is_some head
      then Json.fail Corrupt_store "history chain extends below zero";
      batches)
    else (
      match head with
      | None -> Json.fail Corrupt_store "history chain interrupted"
      | Some digest ->
        check_digest digest;
        let batch = read_batch digest in
        if batch.sequence <> sequence
        then Json.fail Corrupt_store "history chain identity mismatch";
        let bytes_seen = bytes_seen + batch.length in
        if bytes_seen > Admission.Limit.ceiling History_batch_bytes
        then Json.fail Corrupt_store "history metadata exceeds retained byte limit";
        collect (sequence - 1) batch.previous (batch :: batches) bytes_seen)
  in
  let capture, receipts =
    List.fold
      (collect sequence head [] 0)
      ~init:(empty workspace, String.Map.empty)
      ~f:replay_batch
  in
  let capture =
    match from with
    | None -> capture
    | Some source ->
      let locations =
        Map.fold capture.files ~init:String.Map.empty ~f:(fun ~key ~data:_ locations ->
          match Map.find source.Capture.locations key with
          | None -> locations
          | Some location -> Map.set locations ~key ~data:location)
      in
      let from_source (capture : Capture.t) =
        Capture.with_cold_counts
          { capture with
            locations
          ; redirects = source.redirects
          ; cold_membership = source.cold_membership
          ; cold_blobs = source.cold_blobs
          ; segment_bytes = source.segment_bytes
          }
          source.cold_sessions
      in
      { (from_source capture) with recent = List.map capture.recent ~f:from_source }
  in
  validate_capture_objects ~root capture;
  capture, receipts
;;

let relative_of_entry kind digest =
  match kind with
  | History_segment.Batch -> batch_name digest
  | History_segment.Blob -> blob_name digest
;;

let add_location ~relative locations (object_ : History_segment.location) =
  let name = relative_of_entry object_.kind object_.digest in
  let location =
    File_content.Location.extent ~relative ~offset:object_.offset ~length:object_.length
    |> Disk.unwrap
  in
  Map.set locations ~key:name ~data:location
;;

let cold_location ~workspace ~destination name =
  let relative =
    History_cold_catalog.archive_path
      ~workspace
      ~relative:(Option.value (String.chop_prefix name ~prefix:"history/") ~default:name)
  in
  File_content.Location.archive ~directory:destination ~relative |> Disk.unwrap
;;

let read_cold_catalog t =
  let marker = path t History_cold_catalog.marker in
  match Eio.Path.kind ~follow:false marker with
  | `Not_found -> None
  | `Regular_file ->
    let bytes = Disk.read_with_limit marker ~max_bytes:(64 * 1024 * 1024) in
    Some (History_cold_catalog.decode bytes ~workspace:t.workspace |> Disk.unwrap)
  | _ -> Json.fail Corrupt_store "cold history catalog must be a regular file"
;;

let has_hot_owner (capture : Capture.t) ~cold_sessions digest =
  Option.value_map (Map.find capture.blob_owners digest) ~default:false ~f:(fun owners ->
    not (Set.is_subset owners ~of_:cold_sessions))
;;

let check_catalog capture (catalog : History_cold_catalog.t) =
  Set.iter (History_cold_catalog.sessions catalog) ~f:(fun id ->
    match Capture.session capture id with
    | Some session when Session.archived session -> ()
    | None | Some _ -> Json.fail Corrupt_store "cold history session is absent or open");
  Set.iter catalog.blobs ~f:(fun digest ->
    if not (Map.mem capture.Capture.files (blob_name digest))
    then Json.fail Corrupt_store "cold payload inventory includes an absent blob")
;;

let install_catalog capture (catalog : History_cold_catalog.t) ~locations =
  let locations, cold_blobs =
    Set.fold
      catalog.blobs
      ~init:(locations, String.Set.empty)
      ~f:(fun (locations, cold_blobs) digest ->
        let name = blob_name digest in
        let already_local =
          Option.bind (Map.find locations name) ~f:File_content.Location.relative
          |> Option.value_map ~default:false ~f:(String.equal name)
        in
        if already_local
        then locations, cold_blobs
        else (
          let location =
            cold_location
              ~workspace:capture.Capture.workspace
              ~destination:catalog.destination
              name
          in
          Map.set locations ~key:name ~data:location, Set.add cold_blobs digest))
  in
  (* Old captures retain logical inventory and an opening file descriptor
     survives unlink. All future accesses share the verified physical routing. *)
  Atomic.set capture.redirects locations;
  let sessions = History_cold_catalog.sessions catalog in
  Atomic.set capture.cold_membership sessions;
  let install (capture : Capture.t) =
    Capture.with_cold_counts { capture with locations; cold_blobs } sessions
  in
  { (install capture) with recent = List.map capture.recent ~f:install }
;;

let sealed_source catalog number (seal : seal) =
  match
    Option.bind catalog ~f:(fun (catalog : History_cold_catalog.t) ->
      Map.find catalog.checkpoints number)
  with
  | None -> segment_name number, seal.length, None
  | Some checkpoint ->
    ( History_cold_catalog.checkpoint_path checkpoint
    , checkpoint.length
    , Some checkpoint.digest )
;;

let read_marker t =
  let marker = Disk.read (path t segment_marker) in
  let json = Json.parse marker |> Disk.unwrap in
  let seals_rev =
    match Json.optional json "sealed_segments" with
    | None -> []
    | Some value ->
      List.rev_map (Json.list value) ~f:(fun entry ->
        let head = Json.text (Json.field entry "head") in
        check_digest head;
        let length = Json.integer (Json.field entry "length") in
        if length <= 0 || length > History_segment.maximum_segment_bytes
        then Json.fail Corrupt_store "invalid sealed history segment length";
        { length; head })
  in
  if
    not
      (String.equal
         marker
         (marker_bytes
            ~workspace:t.workspace
            ~loose_head_bytes:t.loose_head_bytes
            ~seals_rev))
  then Json.fail Corrupt_store "history segment marker differs from its journal base";
  marker, seals_rev
;;

let require_empty_segment path =
  match History_segment.check_end path ~expected_end:0 with
  | Error { Problem.kind = Conflict; _ } ->
    Json.fail Corrupt_store "unlisted history segment is not empty"
  | result -> Disk.unwrap result
;;

let verify_segment_names t ~active =
  let history = path t "history" in
  match Eio.Path.kind ~follow:false history with
  | `Not_found -> ()
  | `Directory ->
    List.iter (Eio.Path.read_dir history) ~f:(fun name ->
      if
        String.is_prefix name ~prefix:segment_stem && String.is_suffix name ~suffix:".wgs"
      then (
        let number =
          if String.equal name (segment_basename 0)
          then 0
          else (
            let suffix = String.chop_prefix_exn name ~prefix:segment_stem in
            match Int.of_string_opt (String.chop_suffix_exn suffix ~suffix:".wgs") with
            | Some number when number > 0 && String.equal name (segment_basename number)
              -> number
            | _ -> Json.fail Corrupt_store "invalid history segment filename")
        in
        if number = active + 1
        then require_empty_segment Eio.Path.(history / name)
        else if number > active
        then Json.fail Corrupt_store "history segment has no authorization"))
  | _ -> Json.fail Corrupt_store "history must be real directory"
;;

let recover_segment t =
  match Eio.Path.kind ~follow:false (path t segment_marker) with
  | `Not_found ->
    if Option.is_some t.cold_catalog
    then Json.fail Corrupt_store "cold history catalog has no native journal";
    (* A crash during one-time setup can leave a precreated empty file. An
       append cannot begin until the durable marker authorizes the segment. *)
    verify_segment_names t ~active:(-1);
    (match Eio.Path.kind ~follow:false (path t (segment_name 0)) with
     | `Regular_file | `Not_found -> ()
     | _ -> Json.fail Corrupt_store "expected a regular history segment")
  | `Regular_file ->
    let marker, seals_rev = read_marker t in
    let number = List.length seals_rev in
    Option.iter t.cold_catalog ~f:(fun catalog ->
      if Map.existsi catalog.checkpoints ~f:(fun ~key ~data:_ -> key >= number)
      then Json.fail Corrupt_store "cold checkpoint does not name a sealed segment";
      if not (Map.is_empty catalog.checkpoints)
      then Disk.require_directory (path t "history/checkpoints"));
    verify_segment_names t ~active:number;
    let recovered = ref (t.current, t.receipts) in
    let segment_bytes = ref String.Map.empty in
    let frame_text = String.Hash_set.create () in
    let replay ~relative frame =
      let previous, receipts = !recovered in
      let locations, batches =
        List.fold
          frame
          ~init:(previous.Capture.locations, [])
          ~f:(fun (locations, batches) ((object_ : History_segment.location), bytes) ->
            let name = relative_of_entry object_.kind object_.digest in
            if Map.mem previous.files name
            then Json.fail Corrupt_store "history segment repeats a committed object";
            let locations = add_location ~relative locations object_ in
            match object_.kind with
            | Blob -> locations, batches
            | Batch ->
              let batch =
                decode_batch
                  ~workspace:t.workspace
                  ~digest:object_.digest
                  ~length:object_.length
                  (Json.parse bytes |> Disk.unwrap)
              in
              locations, batch :: batches)
      in
      let capture, receipts =
        List.fold
          (List.rev batches)
          ~init:({ previous with locations }, receipts)
          ~f:replay_batch
      in
      let searchable = String.Hash_set.create () in
      List.iter batches ~f:(fun batch ->
        match batch.change with
        | Create _ | Archive _ -> ()
        | Append (_, _, events) ->
          List.iter events ~f:(fun event ->
            Option.iter (Session_event.searchable_text event) ~f:(fun ref_ ->
              Hash_set.add searchable ref_.digest)));
      List.iter frame ~f:(fun ((object_ : History_segment.location), bytes) ->
        match Map.find capture.files (relative_of_entry object_.kind object_.digest) with
        | Some (digest, length)
          when String.equal digest object_.digest && length = object_.length ->
          if
            History_segment.equal_kind object_.kind Blob && Hash_set.mem searchable digest
          then (
            if not (String.Utf8.is_valid bytes)
            then Json.fail Invalid_argument "searchable text must be complete UTF-8";
            Hash_set.add frame_text digest)
        | _ -> Json.fail Corrupt_store "history frame contains an unreferenced object");
      recovered := capture, receipts
    in
    let identify segment_path =
      match Eio.Path.kind ~follow:false segment_path with
      | `Regular_file -> History_segment.identify segment_path |> Disk.unwrap
      | _ -> Json.fail Corrupt_store "authorized history segment is missing or unsafe"
    in
    List.iteri (List.rev seals_rev) ~f:(fun number seal ->
      let relative, length, digest = sealed_source t.cold_catalog number seal in
      segment_bytes := Map.set !segment_bytes ~key:relative ~data:length;
      let segment_path = path t relative in
      Option.iter digest ~f:(fun digest ->
        File_content.inspect segment_path ~max_bytes:(1024 * 1024 * 1024)
        |> Disk.unwrap
        |> verify_identity ~digest ~size_bytes:length);
      let identity = identify segment_path in
      History_segment.scan ~identity segment_path ~through:length ~f:(replay ~relative)
      |> Disk.unwrap;
      History_segment.check_end ~identity segment_path ~expected_end:length |> Disk.unwrap;
      if not (Option.equal String.equal (Capture.head (fst !recovered)) (Some seal.head))
      then Json.fail Corrupt_store "sealed history segment head differs from its marker");
    let relative = segment_name number in
    let segment_path = path t relative in
    let identity = identify segment_path in
    let end_offset =
      History_segment.recover ~identity segment_path ~f:(replay ~relative) |> Disk.unwrap
    in
    let capture, receipts = !recovered in
    let segment_bytes = Map.set !segment_bytes ~key:relative ~data:end_offset in
    let recent =
      List.map capture.recent ~f:(fun (capture : Capture.t) ->
        { capture with segment_bytes })
    in
    let capture = { capture with segment_bytes; recent } in
    let capture =
      match t.cold_catalog with
      | None -> capture
      | Some catalog ->
        check_catalog capture catalog;
        let locations =
          Set.fold catalog.blobs ~init:capture.locations ~f:(fun locations digest ->
            let name = blob_name digest in
            if Map.mem locations name
            then Json.fail Corrupt_store "cold payload also has a committed native extent";
            match Eio.Path.kind ~follow:false (path t name) with
            | `Regular_file ->
              let location = File_content.Location.loose ~relative:name |> Disk.unwrap in
              Map.set locations ~key:name ~data:location
            | `Not_found
              when not
                     (has_hot_owner
                        capture
                        ~cold_sessions:(History_cold_catalog.sessions catalog)
                        digest) -> locations
            | _ ->
              Json.fail
                Corrupt_store
                "live reference to cold payload is missing a local copy")
        in
        Disk.sync_existing (path t History_cold_catalog.marker);
        install_catalog capture catalog ~locations
    in
    (* Frame replay proved the hash and length of native objects. Only loose
       files and searchable uses of older opaque extents need further reads. *)
    validate_capture_objects ~frame_text ~root:(path t "") capture;
    (* Adopt a complete first frame whose caller lost its acknowledgement, and
       stabilize the authorizing marker if an activating process exited early. *)
    Disk.sync_existing (path t segment_marker);
    Platform.sync_directory (path t "history");
    Platform.sync_directory (path t "");
    t.segment <- Some { number; identity; end_offset; seals_rev; marker };
    t.current <- capture;
    t.receipts <- receipts
  | _ -> Json.fail Corrupt_store "history segment and its marker must be regular files"
;;

let open_with_segment_limit
      ~capacity
      ~planning_blob_location
      ~segment_limit_bytes
      ~fs
      ~root
      ~workspace
  =
  Disk.protect (fun () ->
    Disk.absolute root;
    if
      segment_limit_bytes <= 0
      || segment_limit_bytes
         > History_segment.maximum_segment_bytes - History_segment.maximum_frame_bytes
    then Json.fail Invalid_argument "invalid history segment rotation threshold";
    let t =
      { fs
      ; root
      ; workspace
      ; capacity
      ; planning_blob_location
      ; blob_installation = Eio.Mutex.create ()
      ; segment_limit_bytes
      ; current = empty workspace
      ; receipts = String.Map.empty
      ; loose_head_bytes = None
      ; loose_has_batches = false
      ; segment = None
      ; cold_catalog = None
      ; fenced = false
      ; buffered = None
      ; flushing = None
      }
    in
    let history = path t "history" in
    require_directories t;
    (match Eio.Path.kind ~follow:false history with
     | `Not_found -> ()
     | `Directory ->
       (match Eio.Path.kind ~follow:false (path t "history/HEAD.json") with
        | `Not_found ->
          (* A failed first append can leave a visible but unsynced history
             directory. Its parent must be stable before a future publication. *)
          Platform.sync_directory (path t "")
        | `Regular_file ->
          let head_bytes = Disk.read (path t "history/HEAD.json") in
          let sequence, head = parse_head workspace head_bytes in
          t.loose_head_bytes <- Some head_bytes;
          t.loose_has_batches <- sequence > 0;
          require_directories t;
          let capture, receipts =
            recover ~root:(path t "") ~workspace:t.workspace ~sequence ~head ()
          in
          (* Revalidate first, then make the recovered names durable before
             exposing any receipt. Committed payloads are immutable and were
             synced on installation or adoption. *)
          if sequence > 0
          then (
            Platform.sync_directory (path t "blobs");
            Platform.sync_directory (path t "history/batches"));
          Disk.sync_existing (path t "history/HEAD.json");
          Platform.sync_directory history;
          Platform.sync_directory (path t "");
          t.current <- capture;
          t.receipts <- receipts
        | _ -> Json.fail Corrupt_store "history HEAD must be regular file")
     | _ -> Json.fail Corrupt_store "history must be real directory");
    t.cold_catalog <- read_cold_catalog t;
    recover_segment t;
    t)
;;

let no_planning_blob ~digest:_ = None

let open_with_capacity ~capacity ~fs ~root ~workspace ~planning_blob_location =
  open_with_segment_limit
    ~capacity
    ~planning_blob_location
    ~segment_limit_bytes
    ~fs
    ~root
    ~workspace
;;

let open_with_planning_blob_lookup =
  open_with_capacity ~capacity:Admission.Profile.default
;;

let open_existing =
  open_with_planning_blob_lookup ~planning_blob_location:no_planning_blob
;;

module For_testing = struct
  let open_existing =
    open_with_segment_limit
      ~capacity:Admission.Profile.default
      ~planning_blob_location:no_planning_blob
  ;;
end

let last_committed_head t = Capture.head t.current
let last_committed_sequence t = Capture.sequence t.current

let cached_capture t =
  Json.decode (fun () ->
    require_unfenced t;
    t.current)
;;

let capture t =
  Disk.protect (fun () ->
    require_open t;
    t.current)
;;

let resolve_capture current ~fs ~root ~head =
  Disk.protect (fun () ->
    match Capture.recent_capture current head with
    | Some capture -> capture
    | None ->
      (match head with
       | None -> empty (Capture.workspace current)
       | Some digest ->
         if not (Capture.contains_head current head)
         then Json.fail Conflict "history capture head is not an ancestor";
         let root = Eio.Path.(fs / root) in
         let location =
           Capture.portable_file current ~relative:(batch_name digest) |> Disk.unwrap
         in
         let actual, _, bytes = read_location location ~root ~max_bytes:max_batch_bytes in
         if not (String.equal actual digest)
         then Json.fail Corrupt_store "history batch hash mismatch";
         let json = Json.parse bytes |> Disk.unwrap in
         let sequence = Json.integer (Json.field json "sequence") in
         let capture, _ =
           recover
             ~root
             ~workspace:(Capture.workspace current)
             ~sequence
             ~head
             ~from:current
             ()
         in
         capture))
;;

let capture_at t ~head =
  let open Result.Let_syntax in
  let%bind current = capture t in
  resolve_capture current ~fs:t.fs ~root:t.root ~head
;;

let get t ~session =
  Disk.protect (fun () ->
    require_open t;
    (get_exn t.current session).metadata)
;;

let begin_group t = { capture = t.current; receipts = t.receipts; batches_rev = [] }

let stage_batch group ~capacity ~key ~request_hash ~change ~response =
  let previous = group.capture in
  let sequence = previous.sequence + 1 in
  let decoded = decode_change change in
  let closing_session =
    match decoded with
    | Archive id -> not (Session.archived (get_exn previous id).metadata)
    | Create _ | Append _ -> false
  in
  let check_growth limit used delta =
    if not closing_session
    then
      Admission.check capacity limit ~used ~attempted:(used + delta) ~kind:Blocked
      |> Disk.unwrap
  in
  check_growth History_commits (Capture.hot_commits previous) 1;
  if sequence > Admission.Limit.ceiling History_commits
  then Json.fail Blocked "history commit storage safety ceiling reached";
  let candidate = apply previous decoded in
  validate_response candidate ~change:decoded ~response;
  let json =
    History_storage.Batch.create
      ~workspace:previous.workspace
      ~sequence
      ~previous:previous.head
      ~key
      ~request_hash
      ~change
      ~response
    |> Disk.unwrap
    |> History_storage.Batch.to_json
  in
  let bytes = Json.canonical json in
  if String.length bytes > 4 * 1024 * 1024
  then Json.fail Blocked "history batch exceeds 4MiB; reduce the batch before retrying";
  let metadata_bytes = previous.metadata_bytes + String.length bytes in
  check_growth
    History_batch_bytes
    (Capture.hot_metadata_bytes previous)
    (String.length bytes);
  if metadata_bytes > Admission.Limit.ceiling History_batch_bytes
  then Json.fail Blocked "history metadata storage safety ceiling reached";
  let digest = Json.hash bytes in
  let candidate =
    audit candidate ~change:decoded ~key ~sequence ~digest ~length:(String.length bytes)
  in
  let candidate =
    { candidate with
      head = Some digest
    ; recent = Capture.remember previous
    ; sequence
    ; metadata_bytes
    ; files = add_files candidate.files [ batch_name digest, digest, String.length bytes ]
    }
  in
  ( { capture = candidate
    ; receipts = Map.add_exn group.receipts ~key ~data:(request_hash, response)
    ; batches_rev = (digest, bytes) :: group.batches_rev
    }
  , String.length bytes )
;;

let prepare_segment_file ~path number =
  let segment_path = path (segment_name number) in
  (match Eio.Path.kind ~follow:false segment_path with
   | `Not_found -> History_segment.create segment_path |> Disk.unwrap
   | `Regular_file ->
     require_empty_segment segment_path;
     Disk.sync_existing segment_path;
     Platform.sync_directory (path "history")
   | _ -> Json.fail Corrupt_store "expected a regular history segment");
  History_segment.identify segment_path |> Disk.unwrap
;;

let ensure_segment t =
  match t.segment with
  | Some segment -> segment
  | None ->
    let history = path t "history" in
    Disk.ensure_directory history;
    (* A prior owner may have created an empty file before completing the
       marker. The new authorization is durable before its first append. *)
    (match Eio.Path.kind ~follow:false (path t segment_marker) with
     | `Not_found -> ()
     | _ -> Json.fail Conflict "history segment was activated externally");
    let identity = prepare_segment_file ~path:(path t) 0 in
    let marker =
      marker_bytes
        ~workspace:t.workspace
        ~loose_head_bytes:t.loose_head_bytes
        ~seals_rev:[]
    in
    Disk.replace (path t segment_marker) marker;
    let segment = { number = 0; identity; end_offset = 0; seals_rev = []; marker } in
    t.segment <- Some segment;
    segment
;;

let prepare_flush t pending =
  { fs = t.fs
  ; root = t.root
  ; blob_installation = t.blob_installation
  ; previous = t.current
  ; loose_head_bytes = t.loose_head_bytes
  ; loose_has_batches = t.loose_has_batches
  ; segment = ensure_segment t
  ; segment_limit_bytes = t.segment_limit_bytes
  ; pending
  }
;;

let response fields = Json.obj (("durable", `True) :: fields)

let pending_bytes pending =
  Option.value_map pending ~default:0 ~f:(fun group -> group.bytes)
;;

let flushing_prefix t = Option.map t.flushing ~f:(fun flush -> flush.pending)
let buffered_bytes t = pending_bytes t.buffered + pending_bytes (flushing_prefix t)
let with_blob_installation t ~f = Eio.Mutex.use_rw ~protect:true t.blob_installation f

let verify_reference at location ref_ ~searchable =
  let actual =
    if searchable
    then History_text.inspect_location location ~root:at |> Disk.unwrap
    else
      File_content.Location.inspect location ~root:at ~max_bytes:Resource.max_blob_bytes
      |> Disk.unwrap
  in
  verify_identity
    ~digest:ref_.Session_event.Blob_ref.digest
    ~size_bytes:ref_.size_bytes
    actual
;;

let blob_location (capture : Capture.t) (ref_ : Session_event.Blob_ref.t) =
  let name = blob_name ref_.digest in
  if Map.mem capture.files name
  then Capture.blob capture ref_ |> Disk.unwrap
  else File_content.Location.loose ~relative:name |> Disk.unwrap
;;

let available_blob_location capture ~path (ref_ : Session_event.Blob_ref.t) =
  let name = blob_name ref_.digest in
  if
    Set.mem capture.Capture.cold_blobs ref_.digest
    &&
    match Eio.Path.kind ~follow:false (path name) with
    | `Regular_file -> true
    | _ -> false
  then File_content.Location.loose ~relative:name |> Disk.unwrap
  else blob_location capture ref_
;;

let external_planning_location t (ref_ : Session_event.Blob_ref.t) =
  Option.filter (t.planning_blob_location ~digest:ref_.digest) ~f:(fun _ ->
    let name = blob_name ref_.digest in
    (not (Map.mem t.current.files name))
    &&
    match Eio.Path.kind ~follow:false (path t name) with
    | `Not_found -> true
    | _ -> false)
;;

let verified_external_source t (ref_ : Session_event.Blob_ref.t) =
  let root = path t "" in
  match external_planning_location t ref_ with
  | None ->
    verify_reference
      root
      (available_blob_location t.current ~path:(path t) ref_)
      ref_
      ~searchable:false;
    Existing
  | Some location ->
    verify_reference root location ref_ ~searchable:false;
    Planning_extent location
;;

let verify_searchable_source reference source ~verify_external =
  match source with
  | Inline bytes ->
    if not (String.Utf8.is_valid bytes)
    then Json.fail Invalid_argument "searchable text must be complete UTF-8"
  | Existing -> verify_external reference None
  | Planning_extent location -> verify_external reference (Some location)
;;

let verify_external_searchable t reference location ~validate =
  validate ();
  let location =
    match location with
    | Some location -> location
    | None -> available_blob_location t.current ~path:(path t) reference
  in
  verify_reference (path t "") location reference ~searchable:true
;;

let seal_segment segment ~path ~head ~workspace ~loose_head_bytes =
  if segment.end_offset = 0
  then segment
  else (
    let head = Option.value_exn head in
    let number = segment.number + 1 in
    let seals_rev = { length = segment.end_offset; head } :: segment.seals_rev in
    let marker = marker_bytes ~workspace ~loose_head_bytes ~seals_rev in
    require_segment_end segment (path (segment_name segment.number));
    let identity = prepare_segment_file ~path number in
    (* The predecessor is complete and the successor name is durable before
       the marker authorizes writing the successor. *)
    Disk.replace (path segment_marker) marker;
    { number; identity; end_offset = 0; seals_rev; marker })
;;

let rotate_segment (t : buffered_flush) ~path =
  if t.segment.end_offset < t.segment_limit_bytes
  then t.segment
  else
    seal_segment
      t.segment
      ~path
      ~head:(Capture.head t.previous)
      ~workspace:t.previous.workspace
      ~loose_head_bytes:t.loose_head_bytes
;;

module Buffered_flush = struct
  type t = buffered_flush

  type persisted =
    { locations : History_segment.location list
    ; rehydrated : String.Set.t
    ; segment : segment
    }

  let persist (t : t) =
    Disk.protect (fun () ->
      let root = Eio.Path.(t.fs / t.root) in
      let path relative = Eio.Path.(root / relative) in
      require_history_directories ~path ~loose_has_batches:t.loose_has_batches;
      require_history_head ~path ~expected:t.loose_head_bytes;
      require_marker (path segment_marker) ~expected:t.segment.marker;
      let rehydrated =
        Map.keys t.pending.blobs |> String.Set.of_list |> Set.inter t.previous.cold_blobs
      in
      if not (Set.is_empty rehydrated)
      then
        Eio.Mutex.use_rw ~protect:true t.blob_installation (fun () ->
          Set.iter rehydrated ~f:(fun digest ->
            let blob = Map.find_exn t.pending.blobs digest in
            let name = blob_name digest in
            let size_bytes = blob.reference.size_bytes in
            let target = path name in
            let location = File_content.Location.loose ~relative:name |> Disk.unwrap in
            (match Eio.Path.kind ~follow:false target with
             | `Not_found ->
               let temporary =
                 Disk.stage_file (path "blobs") ~basename:digest ~write:(fun dst ->
                   match blob.source with
                   | Inline bytes -> Disk.write_new dst bytes
                   | Existing | Planning_extent _ ->
                     let source =
                       match blob.source with
                       | Inline _ -> assert false
                       | Existing -> blob_location t.previous blob.reference
                       | Planning_extent source -> source
                     in
                     File_content.Location.stage_copy
                       source
                       ~root
                       ~dst
                       ~max_bytes:(Int.max 1 size_bytes)
                     |> Disk.unwrap
                     |> verify_identity ~digest ~size_bytes)
               in
               Eio.Path.rename temporary target
             | `Regular_file -> Disk.sync_existing target
             | _ -> Json.fail Corrupt_store "rehydrated history payload is unsafe");
            verify_reference root location blob.reference ~searchable:blob.searchable);
          Platform.sync_directory (path "blobs"));
      let verify blob =
        verify_reference
          root
          (available_blob_location t.previous ~path blob.reference)
          blob.reference
          ~searchable:blob.searchable
      in
      let remaining_bytes = ref (History_segment.maximum_group_bytes - t.pending.bytes) in
      let remaining_entries =
        ref (History_segment.maximum_entries - t.pending.native_blobs - t.pending.members)
      in
      let blobs, adopt =
        Map.fold
          t.pending.blobs
          ~init:([], [])
          ~f:(fun ~key:digest ~data:blob (entries, adopt) ->
            if Set.mem rehydrated digest
            then entries, adopt
            else if Map.mem t.previous.files (blob_name digest)
            then (
              verify blob;
              entries, adopt)
            else (
              match blob.source with
              | Inline bytes ->
                { History_segment.kind = Blob; digest; bytes } :: entries, adopt
              | Planning_extent location
                when blob.reference.size_bytes <= !remaining_bytes
                     && !remaining_entries > 0 ->
                let size_bytes = blob.reference.size_bytes in
                let actual, size, bytes =
                  read_location location ~root ~max_bytes:(Int.max 1 size_bytes)
                in
                verify_identity ~digest ~size_bytes (actual, size);
                remaining_bytes := !remaining_bytes - size_bytes;
                decr remaining_entries;
                { History_segment.kind = Blob; digest; bytes } :: entries, adopt
              | Existing | Planning_extent _ -> entries, blob :: adopt))
      in
      (* An orphan loose file may predate a failed upload sync. Revalidate its
         name and data under the shared installer lock and make it durable
         before any segment frame refers to it. Inline frames skip this path. *)
      if not (List.is_empty adopt)
      then
        Eio.Mutex.use_rw ~protect:true t.blob_installation (fun () ->
          Disk.protect (fun () ->
            List.iter adopt ~f:(fun blob ->
              let { Session_event.Blob_ref.digest; size_bytes } = blob.reference in
              let target = path (blob_name digest) in
              match blob.source, Eio.Path.kind ~follow:false target with
              | Planning_extent location, `Not_found ->
                (* Preserve atomic requests with more pre-existing content
                   than one frame can embed. Publication still depends only on the
                   history journal and its verified loose files. *)
                let stage =
                  Disk.stage_file (path "blobs") ~basename:digest ~write:(fun dst ->
                    File_content.Location.stage_copy
                      location
                      ~root
                      ~dst
                      ~max_bytes:(Int.max 1 size_bytes)
                    |> Disk.unwrap
                    |> verify_identity ~digest ~size_bytes)
                in
                Eio.Path.rename stage target
              | (Existing | Planning_extent _), _ ->
                verify blob;
                Disk.sync_existing target
              | Inline _, _ -> assert false);
            Platform.sync_directory (path "blobs")))
        |> Disk.unwrap;
      let batches =
        List.rev_map t.pending.group.batches_rev ~f:(fun (digest, bytes) ->
          { History_segment.kind = Batch; digest; bytes })
      in
      let segment = rotate_segment t ~path in
      let locations, end_offset =
        History_segment.append
          ~identity:segment.identity
          (path (segment_name segment.number))
          ~expected_end:segment.end_offset
          (batches @ blobs)
        |> Disk.unwrap
      in
      { locations; rehydrated; segment = { segment with end_offset } })
  ;;
end

let publish_capture t flush (persisted : Buffered_flush.persisted) =
  let group = flush.pending.group in
  let relative = segment_name persisted.segment.number in
  let locations =
    List.fold persisted.locations ~init:t.current.locations ~f:(add_location ~relative)
  in
  let locations, redirects =
    Set.fold
      persisted.rehydrated
      ~init:(locations, Atomic.get t.current.redirects)
      ~f:(fun (locations, redirects) digest ->
        let name = blob_name digest in
        let location = File_content.Location.loose ~relative:name |> Disk.unwrap in
        ( Map.set locations ~key:name ~data:location
        , Map.set redirects ~key:name ~data:location ))
  in
  if not (Set.is_empty persisted.rehydrated) then Atomic.set t.current.redirects redirects;
  let cold_blobs = Set.diff group.capture.cold_blobs persisted.rehydrated in
  let segment_bytes =
    Map.set t.current.segment_bytes ~key:relative ~data:persisted.segment.end_offset
  in
  let recent =
    List.map group.capture.recent ~f:(fun (capture : Capture.t) ->
      { capture with locations; cold_blobs; segment_bytes })
  in
  t.current <- { group.capture with locations; cold_blobs; segment_bytes; recent };
  t.segment <- Some persisted.segment;
  t.receipts <- group.receipts;
  t.fenced <- false
;;

let commit
      t
      ?(blobs = String.Map.empty)
      ?(blob_bytes = 0)
      ?(native_blobs = 0)
      ~key
      ~request_hash
      ~change
      ~response
      ()
  =
  require_open t;
  let group, batch_bytes =
    stage_batch (begin_group t) ~capacity:t.capacity ~key ~request_hash ~change ~response
  in
  let bytes = blob_bytes + batch_bytes in
  if bytes > History_segment.maximum_group_bytes
  then Json.fail Blocked "history group exceeds its byte limit";
  t.fenced <- true;
  let flush = prepare_flush t { group; blobs; bytes; native_blobs; members = 1 } in
  let persisted = Buffered_flush.persist flush |> Disk.unwrap in
  publish_capture t flush persisted;
  response
;;

let uncertain_flush t error =
  t.fenced <- true;
  t.buffered <- None;
  Error
    (Problem.create
       Outcome_unknown
       ("buffered history flush requires workspace recovery: " ^ error.Problem.message))
;;

let start_buffered_flush t ?(validate = Fn.id) () =
  match t.flushing, t.buffered with
  | Some _, _ ->
    Error (Problem.create Conflict "buffered history flush is already active")
  | None, None -> Ok None
  | None, Some pending ->
    (match
       Disk.protect (fun () ->
         validate ();
         require_open t;
         prepare_flush t pending)
     with
     | Error error -> uncertain_flush t error
     | Ok flush ->
       t.flushing <- Some flush;
       t.buffered <- None;
       Ok (Some flush))
;;

let finish_buffered_flush t flush result =
  (match t.flushing with
   | Some pending when phys_equal pending flush -> ()
   | None | Some _ -> invalid_arg "buffered history flush does not own this journal");
  t.flushing <- None;
  match result with
  | Ok persisted ->
    publish_capture t flush persisted;
    Ok true
  | Error error -> uncertain_flush t error
;;

let flush_buffered t ?validate ?(on_before_publish = ignore) () =
  Result.bind (start_buffered_flush t ?validate ()) ~f:(function
    | None -> Ok false
    | Some flush ->
      on_before_publish flush.previous;
      finish_buffered_flush t flush (Buffered_flush.persist flush))
;;

let create t metadata ~key ~request_hash =
  Disk.protect (fun () ->
    ignore (flush_buffered t () |> Disk.unwrap : bool);
    match Disk.unwrap (lookup_receipt t ~key ~request_hash) with
    | Some response -> response
    | None ->
      if not (Id.Workspace.equal t.workspace (Session.workspace metadata))
      then Json.fail Invalid_argument "session workspace mismatch";
      if
        Session.archived metadata
        || Option.is_some (Session.last_event_at_unix_ms metadata)
      then
        Json.fail
          Invalid_argument
          "new session must be unarchived without a last-event timestamp";
      if Map.mem t.current.sessions (Session.id metadata)
      then Json.fail Conflict "session ID already exists";
      Option.iter (Session.parent metadata) ~f:(fun ref_ ->
        ignore (Disk.unwrap (Capture.event t.current ref_) : Session_event.t));
      commit
        t
        ~key
        ~request_hash
        ~change:
          (Json.obj [ "kind", Json.string "create"; "session", Session.to_json metadata ])
        ~response:
          (response [ "session", Session.to_json metadata; "through", Json.int 0 ])
        ())
;;

let archive t ~session ~key ~request_hash =
  Disk.protect (fun () ->
    ignore (flush_buffered t () |> Disk.unwrap : bool);
    match Disk.unwrap (lookup_receipt t ~key ~request_hash) with
    | Some response -> response
    | None ->
      if Set.mem t.current.cold_sessions session
      then Json.fail Conflict "session history is already in cold storage";
      let metadata = Session.archive (get_exn t.current session).metadata in
      commit
        t
        ~key
        ~request_hash
        ~change:
          (Json.obj
             [ "kind", Json.string "archive"
             ; "session_id", Session_id.jsonaf_of_t session
             ])
        ~response:(response [ "session", Session.to_json metadata ])
        ())
;;

let prepare_append
      capture
      ~capacity
      ~session
      ~actor
      ~run
      ~now_unix_ms
      ~inputs
      ~key
      ~install
  =
  if not (String.is_prefix key ~prefix:(Id.Actor.to_string actor ^ ":"))
  then Json.fail Invalid_argument "history key must be actor scoped";
  let state = get_exn capture session in
  ignore
    (Session.with_last_event_at_unix_ms state.metadata now_unix_ms |> Disk.unwrap
     : Session.t);
  if Session.archived state.metadata then Json.fail Conflict "session archived";
  if List.is_empty inputs || List.length inputs > 128
  then Json.fail Invalid_argument "append requires 1..128 events";
  let inline_bytes =
    List.sum
      (module Int)
      inputs
      ~f:(fun input ->
        List.sum
          (module Int)
          (Session_event.Input.contents input)
          ~f:(function
            | Session_event.Content.Inline bytes -> String.length bytes
            | Session_event.Content.Blob _ -> 0))
  in
  if inline_bytes > 16 * 1024 * 1024
  then Json.fail Invalid_argument "append inline bytes exceed 16MiB";
  let new_inputs, _ =
    List.fold inputs ~init:([], String.Map.empty) ~f:(fun (new_inputs, pending) input ->
      let id = Session_event.Input.client_id input in
      let identity =
        match Map.find state.by_client id with
        | Some event -> Some (Session_event.identity_hash event)
        | None -> Option.map (Map.find pending id) ~f:Session_event.Input.identity_hash
      in
      match identity with
      | Some identity ->
        if not (String.equal identity (Session_event.Input.identity_hash input))
        then Json.fail Idempotency_conflict "client event ID reused with changed content";
        new_inputs, pending
      | None -> (id, input) :: new_inputs, Map.add_exn pending ~key:id ~data:input)
  in
  let upper_bound = state.upper_bound + List.length new_inputs in
  Admission.check
    capacity
    Session_sequence
    ~used:state.upper_bound
    ~attempted:upper_bound
    ~kind:Blocked
  |> Disk.unwrap;
  (* Validate all references before any IO. *)
  let _, seen, pending =
    List.fold
      (List.rev new_inputs)
      ~init:(state.upper_bound, state.by_client, [])
      ~f:(fun (previous, seen, pending) (id, input) ->
        let sequence = previous + 1 in
        let ref_ = Session.Event_ref.create ~session ~sequence |> Disk.unwrap in
        let event =
          Session_event.commit input ~ref_ ~actor ~run ~install:(function
            | Session_event.Content.Inline bytes ->
              Session_event.Blob_ref.create
                ~digest:(Json.hash bytes)
                ~size_bytes:(String.length bytes)
              |> Disk.unwrap
            | Session_event.Content.Blob ref_ -> ref_)
        in
        sequence, Map.add_exn seen ~key:id ~data:event, (input, event) :: pending)
  in
  let events =
    List.rev_map pending ~f:(fun (input, event) ->
      let install_content ~searchable content ref_ =
        let inline =
          match content with
          | Session_event.Content.Inline bytes -> Some bytes
          | Blob _ -> None
        in
        install ref_ ~inline ~searchable
      in
      List.iter (Session_event.attachments event) ~f:(fun ref_ ->
        install ref_ ~inline:None ~searchable:false);
      install_content
        ~searchable:false
        (Session_event.Input.payload input)
        (Session_event.payload event);
      Option.iter (Session_event.Input.searchable_text input) ~f:(fun content ->
        let ref_ = Option.value_exn (Session_event.searchable_text event) in
        install_content ~searchable:true content ref_);
      event)
  in
  let refs =
    List.map inputs ~f:(fun input ->
      Session_event.ref_ (Map.find_exn seen (Session_event.Input.client_id input))
      |> Session.Event_ref.to_json)
  in
  ( Json.obj
      [ "kind", Json.string "append"
      ; "session_id", Session_id.jsonaf_of_t session
      ; "actor", Id.Actor.jsonaf_of_t actor
      ; "run", Option.value_map run ~default:`Null ~f:Id.Run.jsonaf_of_t
      ; "committed_at_unix_ms", Option.value_map now_unix_ms ~default:`Null ~f:Json.int64
      ; "events", `Array (List.map events ~f:Session_event.to_json)
      ]
  , response
      [ "session_id", Session_id.jsonaf_of_t session
      ; "through", Json.int upper_bound
      ; "events", `Array refs
      ] )
;;

let append
      t
      ~session
      ~actor
      ?run
      ?now_unix_ms
      ?(on_before_publish = ignore)
      ~inputs
      ~key
      ~request_hash
      ()
  =
  Disk.protect (fun () ->
    ignore (flush_buffered t () |> Disk.unwrap : bool);
    match Disk.unwrap (lookup_receipt t ~key ~request_hash) with
    | Some response -> response
    | None ->
      on_before_publish t.current;
      let blobs = ref String.Map.empty in
      let blob_bytes = ref 0 in
      let native_blobs = ref 0 in
      let reserve bytes =
        if bytes > History_segment.maximum_group_bytes - !blob_bytes
        then Json.fail Blocked "history group exceeds its byte limit";
        blob_bytes := !blob_bytes + bytes;
        incr native_blobs
      in
      let install (reference : Session_event.Blob_ref.t) ~inline ~searchable =
        let blob =
          match Map.find !blobs reference.digest with
          | Some blob ->
            if blob.reference.size_bytes <> reference.size_bytes
            then Json.fail Corrupt_store "inconsistent history blob size";
            blob
          | None ->
            let source =
              match inline with
              | None -> verified_external_source t reference
              | Some bytes ->
                if not (Map.mem t.current.files (blob_name reference.digest))
                then reserve (String.length bytes);
                Inline bytes
            in
            { reference; source; searchable = false }
        in
        if searchable && not blob.searchable
        then
          verify_searchable_source
            reference
            blob.source
            ~verify_external:(verify_external_searchable t ~validate:ignore);
        blobs
        := Map.set
             !blobs
             ~key:reference.digest
             ~data:{ blob with searchable = blob.searchable || searchable }
      in
      let change, response =
        prepare_append
          t.current
          ~capacity:t.capacity
          ~session
          ~actor
          ~run
          ~now_unix_ms
          ~inputs
          ~key
          ~install
      in
      commit
        t
        ~blobs:!blobs
        ~blob_bytes:!blob_bytes
        ~native_blobs:!native_blobs
        ~key
        ~request_hash
        ~change
        ~response
        ())
;;

let max_buffered_bytes = History_segment.maximum_group_bytes
let max_buffered_members = 128

type buffer_prefix =
  { capacity : Admission.Profile.t
  ; committed : commit_group
  ; flushing : buffered option
  ; pending : buffered option
  }

let buffer_prefix (t : t) =
  { capacity = t.capacity
  ; committed = begin_group t
  ; flushing = flushing_prefix t
  ; pending = t.buffered
  }
;;

let prefix_bytes prefix = pending_bytes prefix.pending + pending_bytes prefix.flushing

let prepare_buffered_append
      prefix
      ~validate_disk
      ~verify_external
      ~verify_external_searchable
      ~session
      ~actor
      ~run
      ~now_unix_ms
      ~inputs
      ~key
      ~request_hash
      ~available_bytes
  =
  validate_receipt ~key ~request_hash;
  match find_receipt prefix.committed.receipts ~key ~request_hash with
  | Some response ->
    validate_disk ();
    response, prefix.pending
  | None ->
    let pending =
      match prefix.pending with
      | Some pending -> pending
      | None ->
        let group =
          match prefix.flushing with
          | None -> prefix.committed
          | Some flushing -> { flushing.group with batches_rev = [] }
        in
        { group; blobs = String.Map.empty; native_blobs = 0; bytes = 0; members = 0 }
    in
    let accepted =
      Json.obj [ "durable", `False; "session_id", Session_id.jsonaf_of_t session ]
    in
    (match find_receipt pending.group.receipts ~key ~request_hash with
     | Some _ -> accepted, prefix.pending
     | None ->
       let full () =
         Json.fail
           Blocked
           "buffered history capacity is full; retry the same request after backoff"
       in
       let flushing_members =
         Option.value_map prefix.flushing ~default:0 ~f:(fun flushing -> flushing.members)
       in
       if
         flushing_members + pending.members >= max_buffered_members
         || available_bytes <= 0
       then full ();
       let blobs = ref pending.blobs in
       let inline_bytes = ref 0 in
       let native_blobs = ref pending.native_blobs in
       let inline_limit =
         Int.min available_bytes (max_buffered_bytes - prefix_bytes prefix)
       in
       let reserve_native bytes =
         if
           bytes > inline_limit - !inline_bytes
           || !native_blobs >= History_segment.maximum_entries - max_buffered_members
         then full ();
         inline_bytes := !inline_bytes + bytes;
         incr native_blobs
       in
       let install (reference : Session_event.Blob_ref.t) ~inline ~searchable =
         let digest = reference.digest in
         let in_flight =
           Option.bind prefix.flushing ~f:(fun flushing -> Map.find flushing.blobs digest)
         in
         Option.iter in_flight ~f:(fun blob ->
           if blob.reference.size_bytes <> reference.size_bytes
           then Json.fail Corrupt_store "inconsistent history blob size");
         let remembered = Map.find !blobs digest in
         let blob =
           match remembered with
           | Some blob ->
             if blob.reference.size_bytes <> reference.size_bytes
             then Json.fail Corrupt_store "inconsistent history blob size";
             blob
           | None ->
             let source =
               match inline, in_flight with
               | Some bytes, _ ->
                 reserve_native (String.length bytes);
                 Inline bytes
               | None, Some _ -> Existing
               | None, None ->
                 validate_disk ();
                 verify_external reference
             in
             { reference; source; searchable = false }
         in
         if searchable && not blob.searchable
         then (
           let source =
             match blob.source, in_flight with
             | Existing, Some existing -> existing.source
             | (Inline _ | Planning_extent _ | Existing), _ -> blob.source
           in
           verify_searchable_source
             reference
             source
             ~verify_external:verify_external_searchable);
         blobs
         := Map.set
              !blobs
              ~key:digest
              ~data:{ blob with searchable = blob.searchable || searchable }
       in
       let change, response =
         prepare_append
           pending.group.capture
           ~capacity:prefix.capacity
           ~session
           ~actor
           ~run
           ~now_unix_ms
           ~inputs
           ~key
           ~install
       in
       let group, batch_bytes =
         stage_batch
           pending.group
           ~capacity:prefix.capacity
           ~key
           ~request_hash
           ~change
           ~response
       in
       let admitted_bytes = !inline_bytes + batch_bytes in
       let bytes = pending.bytes + admitted_bytes in
       if admitted_bytes > inline_limit then full ();
       ( accepted
       , Some
           { group
           ; blobs = !blobs
           ; native_blobs = !native_blobs
           ; bytes
           ; members = pending.members + 1
           } ))
;;

let buffer_append
      t
      ~session
      ~actor
      ?run
      ?now_unix_ms
      ~inputs
      ~key
      ~request_hash
      ~available_bytes
      ?(validate = Fn.id)
      ()
  =
  Disk.protect (fun () ->
    require_unfenced t;
    let validated =
      lazy
        (validate ();
         require_open t;
         if Option.is_some t.flushing then require_directories t)
    in
    let validate_disk () = Lazy.force validated in
    let response, pending =
      prepare_buffered_append
        (buffer_prefix t)
        ~validate_disk
        ~verify_external:(verified_external_source t)
        ~verify_external_searchable:(verify_external_searchable t ~validate:validate_disk)
        ~session
        ~actor
        ~run
        ~now_unix_ms
        ~inputs
        ~key
        ~request_hash
        ~available_bytes
    in
    t.buffered <- pending;
    response)
;;

module Buffer_admission = struct
  type t = buffer_prefix option Atomic.t

  exception Needs_disk

  let has_blob_reference input =
    let is_blob = function
      | Session_event.Content.Blob _ -> true
      | Inline _ -> false
    in
    let module Input = Session_event.Input in
    (not (List.is_empty (Input.attachments input)))
    || is_blob (Input.payload input)
    || Option.exists (Input.searchable_text input) ~f:is_blob
  ;;

  let try_append
        t
        ~session
        ~actor
        ?run
        ?now_unix_ms
        ~inputs
        ~key
        ~request_hash
        ~available_bytes
        ()
    =
    match Atomic.get t with
    | None -> None
    | Some _ when List.exists inputs ~f:has_blob_reference -> None
    | Some prefix as before ->
      (try
         let result =
           Json.decode (fun () ->
             prepare_buffered_append
               prefix
               ~validate_disk:(fun () -> raise Needs_disk)
               ~verify_external:(fun _ -> raise Needs_disk)
               ~verify_external_searchable:(fun _ _ -> raise Needs_disk)
               ~session
               ~actor
               ~run
               ~now_unix_ms
               ~inputs
               ~key
               ~request_hash
               ~available_bytes)
         in
         let after, result =
           match result with
           | Error problem -> before, Error problem
           | Ok (response, pending) ->
             let prefix = { prefix with pending } in
             Some prefix, Ok (response, prefix_bytes prefix)
         in
         (* The owner can finish I/O while preparation runs. Publish the new
            prefix only if the window remains open at this point. *)
         if Atomic.compare_and_set t before after then Some result else None
       with
       | Needs_disk -> None)
  ;;
end

let with_buffer_admission t ~on_open ~f =
  if t.fenced
  then f ()
  else (
    let offer = Atomic.make (Some (buffer_prefix t)) in
    Exn.protect
      ~f:(fun () ->
        on_open offer;
        f ())
      ~finally:(fun () ->
        let prefix = Atomic.exchange offer None |> Option.value_exn in
        t.buffered <- prefix.pending))
;;

let read_location_range location ~root (ref_ : Session_event.Blob_ref.t) ~offset ~length =
  let digest, size, bytes =
    File_content.Location.inspect_range
      location
      ~root
      ~max_bytes:Resource.max_blob_bytes
      ~expected_size:ref_.size_bytes
      ~offset
      ~length
    |> Disk.unwrap
  in
  verify_identity ~digest:ref_.digest ~size_bytes:ref_.size_bytes (digest, size);
  bytes, size
;;

let read_blob_range t ref_ ~offset ~length =
  Disk.protect (fun () ->
    require_open t;
    let location =
      match external_planning_location t ref_ with
      | Some location -> location
      | None -> blob_location t.current ref_
    in
    read_location_range location ~root:(path t "") ref_ ~offset ~length)
;;

let read_capture_blob capture ~fs ~root ref_ ~offset ~length =
  Disk.protect (fun () ->
    let location = Capture.blob capture ref_ |> Disk.unwrap in
    read_location_range location ~root:Eio.Path.(fs / root) ref_ ~offset ~length)
;;

let inline_blob_for_planning t ~digest =
  Disk.protect (fun () ->
    require_open t;
    check_digest digest;
    let name = blob_name digest in
    Option.map (Map.find t.current.locations name) ~f:(fun location ->
      let _, size_bytes = Map.find_exn t.current.files name in
      let actual, size, bytes =
        read_location
          location
          ~root:(path t "")
          ~max_bytes:History_segment.maximum_group_bytes
      in
      verify_identity ~digest ~size_bytes (actual, size);
      bytes))
;;

let cached_admission t =
  Json.decode (fun () ->
    if t.fenced
    then
      Json.fail
        Outcome_unknown
        "history owner fenced; reopen workspace before health capture";
    let meter limit used =
      Admission.create ~profile:t.capacity limit ~used |> Disk.unwrap
    in
    [ meter History_commits (Capture.hot_commits t.current)
    ; meter History_batch_bytes (Capture.hot_metadata_bytes t.current)
    ; meter Session_sequence t.current.maximum_session_sequence
    ])
;;

let admission t =
  Disk.protect (fun () ->
    require_open t;
    cached_admission t |> Disk.unwrap)
;;

module Cold = struct
  type estimate =
    { commits : int
    ; metadata_bytes : int
    ; reclaimable_bytes : int
    ; copy_bytes : int
    }

  type object_ =
    { name : string
    ; digest : string
    ; length : int
    }

  type sealed =
    { number : int
    ; name : string
    ; length : int
    ; identity : History_segment.identity
    ; prior_checkpoint : string option
    ; previous_head : string option
    ; head : string
    }

  type plan =
    { fs : Eio.Fs.dir_ty Eio.Path.t
    ; root : string
    ; capture : Capture.t
    ; destination : string
    ; old_catalog : History_cold_catalog.t option
    ; sessions : Session_id.Set.t
    ; blobs_to_move : String.Set.t
    ; objects : object_ list
    ; sources : sealed list
    ; estimate : estimate
    }

  type replacement =
    { source : sealed
    ; source_digest : string
    ; source_stamp : Resource_prefix_cache.Stamp.t
    ; checkpoint : History_cold_catalog.checkpoint
    ; identity : History_segment.identity
    ; checkpoint_stamp : Resource_prefix_cache.Stamp.t
    ; locations : History_segment.location list
    }

  type staged =
    { plan : plan
    ; manifest : string
    ; witnesses : (string * Resource_prefix_cache.Stamp.t) list
    ; replacements : replacement list
    }

  let cohort_objects (capture : Capture.t) sessions =
    let batches =
      Set.fold sessions ~init:[] ~f:(fun objects session ->
        List.fold
          (Map.find_multi capture.batches session)
          ~init:objects
          ~f:(fun objects (digest, length) ->
            { name = batch_name digest; digest; length } :: objects))
    in
    let blobs =
      Set.fold sessions ~init:String.Map.empty ~f:(fun blobs id ->
        match Map.find capture.sessions id with
        | None -> blobs
        | Some session ->
          Map.fold session.events ~init:blobs ~f:(fun ~key:_ ~data:event blobs ->
            List.fold
              (Session_event.blob_references event)
              ~init:blobs
              ~f:(fun blobs ref_ -> Map.set blobs ~key:ref_.digest ~data:ref_.size_bytes)))
    in
    batches, blobs
  ;;

  let footprint (capture : Capture.t) ~sessions =
    let sessions = Set.diff sessions capture.cold_sessions in
    let batches, blobs = cohort_objects capture sessions in
    let all_cold = Set.union sessions capture.cold_sessions in
    let movable =
      Map.filter_keys blobs ~f:(fun digest ->
        (not
           (has_hot_owner capture ~cold_sessions:all_cold digest
            || Set.mem capture.cold_blobs digest))
        && Option.value_map
             (Map.find capture.locations (blob_name digest))
             ~default:false
             ~f:(fun location ->
               Option.value_map
                 (File_content.Location.relative location)
                 ~default:false
                 ~f:(fun relative -> String.is_prefix relative ~prefix:"history/")))
    in
    let touched =
      Map.fold movable ~init:String.Set.empty ~f:(fun ~key:digest ~data:_ touched ->
        Option.bind
          (Map.find capture.locations (blob_name digest))
          ~f:File_content.Location.relative
        |> Option.value_map ~default:touched ~f:(Set.add touched))
    in
    let metadata_bytes = List.sum (module Int) batches ~f:(fun batch -> batch.length) in
    let copy_bytes =
      Set.fold
        touched
        ~init:(metadata_bytes + (Map.data blobs |> List.sum (module Int) ~f:Fn.id))
        ~f:(fun total name -> total + Map.find_exn capture.segment_bytes name)
    in
    let estimate =
      { commits = List.length batches
      ; metadata_bytes
      ; reclaimable_bytes = Map.data movable |> List.sum (module Int) ~f:Fn.id
      ; copy_bytes
      }
    in
    estimate, movable, batches, blobs
  ;;

  let estimate capture ~sessions =
    let estimate, _, _, _ = footprint capture ~sessions in
    estimate
  ;;

  let require_idle (t : t) =
    require_open t;
    if Option.is_some t.buffered || Option.is_some t.flushing
    then Json.fail Blocked "wait for buffered history publication before archiving"
  ;;

  let require_destination t destination =
    Disk.absolute destination;
    (match Eio.Path.kind ~follow:false (path t destination) with
     | `Directory -> ()
     | `Not_found ->
       Json.fail Storage_unavailable "history archive destination is unavailable"
     | _ ->
       Json.fail Invalid_argument "history archive destination must be a real directory");
    let destination = Platform.realpath destination in
    let workspace = Platform.realpath t.root in
    let target =
      Filename.concat
        destination
        (History_cold_catalog.archive_path ~workspace:t.workspace ~relative:"")
    in
    if
      String.equal destination workspace
      || String.is_prefix target ~prefix:(workspace ^ "/")
    then
      Json.fail
        Invalid_argument
        "history archive destination must be outside the live workspace";
    Option.iter t.cold_catalog ~f:(fun catalog ->
      if not (String.equal catalog.destination destination)
      then
        Json.fail Conflict "workspace history is bound to a different archive destination");
    destination
  ;;

  let with_layout_publication t f =
    t.fenced <- true;
    let result =
      match Disk.protect f with
      | Ok result -> result
      | Error problem ->
        Json.fail
          Outcome_unknown
          ("history layout publication requires reopen: " ^ problem.message)
    in
    t.fenced <- false;
    result
  ;;

  let prepare (t : t) ~destination ~sessions ~max_bytes =
    Disk.protect (fun () ->
      require_idle t;
      if max_bytes <= 0
      then Json.fail Invalid_argument "history archive byte budget must be positive";
      let capture = t.current in
      let sessions = Set.diff sessions capture.cold_sessions in
      if Set.is_empty sessions
      then None
      else (
        Set.iter sessions ~f:(fun id ->
          match Capture.session capture id with
          | Some session when Session.archived session -> ()
          | None | Some _ ->
            Json.fail Conflict "history archive cohort contains an absent or open session");
        let destination = require_destination t destination in
        let estimate, movable, batches, blobs = footprint capture ~sessions in
        if estimate.copy_bytes > max_bytes
        then Json.fail Blocked "history archive cohort exceeds this cycle's byte budget";
        let names =
          Map.fold movable ~init:String.Set.empty ~f:(fun ~key:digest ~data:_ names ->
            let location = Map.find_exn capture.locations (blob_name digest) in
            match File_content.Location.relative location with
            | Some name -> Set.add names name
            | None ->
              Json.fail Corrupt_store "reclaimable history object has no local extent")
        in
        let objects =
          Map.fold blobs ~init:batches ~f:(fun ~key:digest ~data:length objects ->
            { name = blob_name digest; digest; length } :: objects)
        in
        let segment =
          match t.segment with
          | Some segment -> segment
          | None -> with_layout_publication t (fun () -> ensure_segment t)
        in
        let loose_head =
          Option.bind t.loose_head_bytes ~f:(fun bytes ->
            snd (parse_head t.workspace bytes))
        in
        let preceding_head, sources =
          List.foldi
            (List.rev segment.seals_rev)
            ~init:(loose_head, [])
            ~f:(fun number (previous_head, sources) (seal : seal) ->
              let name, length, prior_checkpoint =
                sealed_source t.cold_catalog number seal
              in
              let sources =
                if Set.mem names name
                then (
                  let identity = History_segment.identify (path t name) |> Disk.unwrap in
                  { number
                  ; name
                  ; length
                  ; identity
                  ; prior_checkpoint
                  ; previous_head
                  ; head = seal.head
                  }
                  :: sources)
                else sources
              in
              Some seal.head, sources)
        in
        let active_name = segment_name segment.number in
        let sources =
          if Set.mem names active_name
          then (
            let next =
              with_layout_publication t (fun () ->
                seal_segment
                  segment
                  ~path:(path t)
                  ~head:(Capture.head capture)
                  ~workspace:t.workspace
                  ~loose_head_bytes:t.loose_head_bytes)
            in
            t.segment <- Some next;
            { number = segment.number
            ; name = active_name
            ; length = segment.end_offset
            ; identity = segment.identity
            ; prior_checkpoint = None
            ; previous_head = preceding_head
            ; head = Option.value_exn (Capture.head capture)
            }
            :: sources)
          else sources
        in
        Some
          { fs = t.fs
          ; root = t.root
          ; capture
          ; destination
          ; old_catalog = t.cold_catalog
          ; sessions
          ; blobs_to_move = String.Set.of_list (Map.keys movable)
          ; objects
          ; sources
          ; estimate
          }))
  ;;

  let require_nonmissing path =
    match Eio.Path.kind ~follow:false path with
    | `Not_found ->
      Json.fail Storage_unavailable "history archive destination is unavailable"
    | _ -> Disk.require_directory path
  ;;

  let same_identity path ~digest ~length =
    File_content.inspect path ~max_bytes:(Int.max 1 length)
    |> Disk.unwrap
    |> verify_identity ~digest ~size_bytes:length
  ;;

  let require_stamp path expected ~message =
    let current = Resource_prefix_cache.Stamp.read path in
    if not (Resource_prefix_cache.Stamp.equal expected current)
    then Json.fail Conflict message
  ;;

  let discard_temporary path =
    Eio.Cancel.protect (fun () ->
      ignore
        (Disk.protect (fun () ->
           match Eio.Path.kind ~follow:false path with
           | `Regular_file -> Eio.Path.unlink path
           | _ -> ())
         : (unit, Problem.t) Result.t))
  ;;

  let link_staged temporary target =
    Exn.protect
      ~f:(fun () ->
        match
          Disk.protect (fun () -> Platform.link_exclusive ~src:temporary ~dst:target)
        with
        | Ok () -> ()
        | Error problem ->
          (match Eio.Path.kind ~follow:false target with
           | `Regular_file -> ()
           | _ -> raise (Json.Decode_error problem)))
      ~finally:(fun () -> discard_temporary temporary)
  ;;

  let install_object parent ~basename ~digest ~length ~copy =
    let target = Eio.Path.(parent / basename) in
    (match Eio.Path.kind ~follow:false target with
     | `Not_found ->
       let temporary = Disk.stage_file parent ~basename ~write:copy in
       link_staged temporary target
     | `Regular_file -> ()
     | _ -> Json.fail Corrupt_store "archive or history checkpoint object is unsafe");
    same_identity target ~digest ~length;
    target
  ;;

  let stage_compact plan root directory inventory (source : sealed) =
    let source_path = Eio.Path.(root / source.name) in
    let source_stamp = Resource_prefix_cache.Stamp.read source_path in
    let source_digest, source_length =
      File_content.inspect source_path ~max_bytes:source.length |> Disk.unwrap
    in
    if
      source_length <> source.length
      || not (Option.for_all source.prior_checkpoint ~f:(String.equal source_digest))
    then
      Json.fail
        Corrupt_store
        "history checkpoint source differs from its seal or inventory";
    let locations = ref [] in
    let length = ref 0 in
    let seen = String.Hash_set.create () in
    let head = ref source.previous_head in
    let verify (location : History_segment.location) bytes =
      let name = relative_of_entry location.kind location.digest in
      if (not (Set.mem inventory name)) || Hash_set.mem seen name
      then
        Json.fail
          Corrupt_store
          "checkpoint source differs from its committed object inventory";
      Hash_set.add seen name;
      match location.kind with
      | Blob -> ()
      | Batch ->
        let batch =
          decode_batch
            ~workspace:(Capture.workspace plan.capture)
            ~digest:location.digest
            ~length:location.length
            (Json.parse bytes |> Disk.unwrap)
        in
        if not (Option.equal String.equal !head batch.previous)
        then
          Json.fail Corrupt_store "checkpoint source batch lineage differs from its seal";
        head := Some location.digest
    in
    let temporary =
      Disk.stage_file directory ~basename:"checkpoint.wgs" ~write:(fun temporary ->
        History_segment.create temporary |> Disk.unwrap;
        History_segment.scan
          source_path
          ~identity:source.identity
          ~through:source.length
          ~f:(fun frame ->
            let entries =
              List.filter_map
                frame
                ~f:(fun ((location : History_segment.location), bytes) ->
                  verify location bytes;
                  if
                    History_segment.equal_kind location.kind Blob
                    && Set.mem plan.blobs_to_move location.digest
                  then None
                  else
                    Some
                      { History_segment.kind = location.kind
                      ; digest = location.digest
                      ; bytes
                      })
            in
            let added, end_offset =
              History_segment.append temporary ~expected_end:!length entries
              |> Disk.unwrap
            in
            locations := List.rev_append added !locations;
            length := end_offset)
        |> Disk.unwrap;
        if
          (not (Option.equal String.equal !head (Some source.head)))
          || Hash_set.length seen <> Set.length inventory
        then
          Json.fail Corrupt_store "checkpoint source is missing committed history objects")
    in
    let digest, length =
      File_content.inspect temporary ~max_bytes:(1024 * 1024 * 1024) |> Disk.unwrap
    in
    let checkpoint = { History_cold_catalog.digest; length } in
    let checkpoint_path =
      Eio.Path.(root / History_cold_catalog.checkpoint_path checkpoint)
    in
    link_staged temporary checkpoint_path;
    same_identity checkpoint_path ~digest ~length;
    require_stamp
      source_path
      source_stamp
      ~message:"history checkpoint source changed during copy";
    Platform.sync_directory directory;
    let identity = History_segment.identify checkpoint_path |> Disk.unwrap in
    let checkpoint_stamp = Resource_prefix_cache.Stamp.read checkpoint_path in
    { source
    ; source_digest
    ; source_stamp
    ; checkpoint
    ; identity
    ; checkpoint_stamp
    ; locations = !locations
    }
  ;;

  let archive_relative plan name =
    History_cold_catalog.archive_path
      ~workspace:(Capture.workspace plan.capture)
      ~relative:(Option.value (String.chop_prefix name ~prefix:"history/") ~default:name)
  ;;

  let copy plan =
    Disk.protect (fun () ->
      let root = Eio.Path.(plan.fs / plan.root) in
      let destination = Eio.Path.(plan.fs / plan.destination) in
      require_nonmissing destination;
      let at name = Eio.Path.(destination / archive_relative plan name) in
      List.iter [ ""; "batches"; "blobs"; "manifests" ] ~f:(fun name ->
        Disk.ensure_directory (at name));
      let witnesses =
        List.map plan.objects ~f:(fun (object_ : object_) ->
          let relative = archive_relative plan object_.name in
          let path = Eio.Path.(destination / relative) in
          let parent, basename = Option.value_exn (Eio.Path.split path) in
          let location =
            Capture.portable_file plan.capture ~relative:object_.name |> Disk.unwrap
          in
          let path =
            install_object
              parent
              ~basename
              ~digest:object_.digest
              ~length:object_.length
              ~copy:(fun dst ->
                File_content.Location.stage_copy
                  location
                  ~root
                  ~dst
                  ~max_bytes:(Int.max 1 object_.length)
                |> Disk.unwrap
                |> verify_identity ~digest:object_.digest ~size_bytes:object_.length)
          in
          relative, Resource_prefix_cache.Stamp.read path)
      in
      Platform.sync_directory (at "batches");
      Platform.sync_directory (at "blobs");
      let manifest_bytes =
        Json.obj
          [ "version", Json.string "1"
          ; "workspace_id", Id.Workspace.jsonaf_of_t (Capture.workspace plan.capture)
          ; ( "history_head"
            , Option.value_map (Capture.head plan.capture) ~default:`Null ~f:Json.string )
          ; ( "sessions"
            , `Array (Set.to_list plan.sessions |> List.map ~f:Session_id.jsonaf_of_t) )
          ; ( "objects"
            , `Array
                (List.map plan.objects ~f:(fun object_ ->
                   Json.obj
                     [ "path", Json.string (archive_relative plan object_.name)
                     ; "digest", Json.string object_.digest
                     ; "size_bytes", Json.int object_.length
                     ])) )
          ]
        |> Json.canonical
      in
      if String.length manifest_bytes > 64 * 1024 * 1024
      then Json.fail Blocked "archive manifest exceeds its storage bound";
      let digest = Json.hash manifest_bytes in
      let name = digest ^ ".json" in
      let manifest_path =
        install_object
          (at "manifests")
          ~basename:name
          ~digest
          ~length:(String.length manifest_bytes)
          ~copy:(fun dst -> Disk.write_new dst manifest_bytes)
      in
      Platform.sync_directory (at "manifests");
      Platform.sync_directory (at "");
      Platform.sync_directory destination;
      let witnesses =
        ( archive_relative plan ("manifests/" ^ name)
        , Resource_prefix_cache.Stamp.read manifest_path )
        :: witnesses
      in
      let replacements =
        if List.is_empty plan.sources
        then []
        else (
          let directory = Eio.Path.(root / "history/checkpoints") in
          Disk.ensure_directory directory;
          let inventories =
            List.map plan.sources ~f:(fun source -> source.name, String.Set.empty)
            |> String.Map.of_alist_exn
          in
          let inventories =
            Map.fold
              plan.capture.locations
              ~init:inventories
              ~f:(fun ~key ~data inventories ->
                match File_content.Location.relative data with
                | Some path when Map.mem inventories path ->
                  Map.change
                    inventories
                    path
                    ~f:(Option.map ~f:(fun names -> Set.add names key))
                | None | Some _ -> inventories)
          in
          List.map plan.sources ~f:(fun source ->
            stage_compact
              plan
              root
              directory
              (Map.find_exn inventories source.name)
              source))
      in
      { plan; manifest = digest; witnesses; replacements })
  ;;

  let require_catalog t expected =
    let expected =
      Option.map expected ~f:(History_cold_catalog.encode ~workspace:t.workspace)
    in
    let marker = path t History_cold_catalog.marker in
    let found =
      match Eio.Path.kind ~follow:false marker with
      | `Not_found -> None
      | `Regular_file -> Some (Disk.read_with_limit marker ~max_bytes:(64 * 1024 * 1024))
      | _ -> Json.fail Corrupt_store "cold history catalog must be a regular file"
    in
    if not (Option.equal String.equal found expected)
    then Json.fail Conflict "cold history catalog changed while archive was being built"
  ;;

  let persist_catalog t catalog =
    let bytes = History_cold_catalog.encode catalog ~workspace:t.workspace in
    if String.length bytes > 64 * 1024 * 1024
    then Json.fail Blocked "cold history catalog exceeds its storage bound";
    with_layout_publication t (fun () ->
      Disk.replace (path t History_cold_catalog.marker) bytes);
    t.cold_catalog <- Some catalog
  ;;

  let retired_file (retired : History_cold_catalog.retired) =
    match retired.source_checkpoint with
    | None -> segment_name retired.segment
    | Some _ -> History_cold_catalog.checkpoint_path retired.source
  ;;

  let verify_manifest t destination digest =
    let directory = path t destination in
    let archive relative =
      Eio.Path.(
        directory / History_cold_catalog.archive_path ~workspace:t.workspace ~relative)
    in
    List.iter [ ""; "manifests"; "blobs"; "batches" ] ~f:(fun relative ->
      require_nonmissing (archive relative));
    let manifest = archive ("manifests/" ^ digest ^ ".json") in
    (match Eio.Path.kind ~follow:false manifest with
     | `Not_found ->
       Json.fail Storage_unavailable "history archive manifest is unavailable"
     | _ -> ());
    let bytes = Disk.read_with_limit manifest ~max_bytes:(64 * 1024 * 1024) in
    if not (String.equal (Json.hash bytes) digest)
    then Json.fail Corrupt_store "history archive manifest digest mismatch";
    let manifest = Json.parse bytes |> Disk.unwrap in
    if
      (not (String.equal (Json.text (Json.field manifest "version")) "1"))
      || not
           (Id.Workspace.equal
              t.workspace
              (Id.Workspace.t_of_jsonaf (Json.field manifest "workspace_id")))
    then Json.fail Corrupt_store "history archive manifest workspace or version mismatch";
    List.iter
      (Json.list (Json.field manifest "objects"))
      ~f:(fun entry ->
        let digest = Json.text (Json.field entry "digest") in
        check_digest digest;
        let length = Json.integer (Json.field entry "size_bytes") in
        let name = Json.text (Json.field entry "path") in
        let relative_paths = [ "blobs/" ^ digest; "batches/" ^ digest ^ ".json" ] in
        match
          List.find relative_paths ~f:(fun relative ->
            String.equal
              name
              (History_cold_catalog.archive_path ~workspace:t.workspace ~relative))
        with
        | None ->
          Json.fail
            Corrupt_store
            "history archive manifest contains an unsafe object identity"
        | Some relative ->
          if length < 0
          then Json.fail Corrupt_store "invalid history archive object length";
          let object_ = archive relative in
          (match Eio.Path.kind ~follow:false object_ with
           | `Not_found ->
             Json.fail
               Storage_unavailable
               "history archive manifest object is unavailable"
           | _ -> ());
          same_identity object_ ~digest ~length)
  ;;

  let reclaim (t : t) =
    Disk.protect (fun () ->
      match t.cold_catalog with
      | None | Some { retired = []; _ } -> ()
      | Some catalog ->
        require_idle t;
        require_catalog t (Some catalog);
        let archives = String.Hash_set.create () in
        List.iter catalog.retired ~f:(fun retired ->
          let old = path t (retired_file retired) in
          (match Eio.Path.kind ~follow:false old with
           | `Not_found -> ()
           | `Regular_file ->
             if not (Hash_set.mem archives retired.manifest)
             then (
               let destination = require_destination t catalog.destination in
               verify_manifest t destination retired.manifest;
               Hash_set.add archives retired.manifest);
             same_identity old ~digest:retired.source.digest ~length:retired.source.length;
             Eio.Path.unlink old
           | _ -> Json.fail Corrupt_store "retired history segment is unsafe");
          Platform.sync_directory (Disk.parent old));
        persist_catalog t { catalog with retired = [] })
  ;;

  let publish (t : t) plan staged ~validate =
    Disk.protect (fun () ->
      require_idle t;
      validate ();
      if (not (phys_equal plan staged.plan)) || not (String.equal t.root plan.root)
      then Json.fail Invalid_argument "archive staging belongs to a different job";
      require_catalog t plan.old_catalog;
      let destination = require_destination t plan.destination in
      let archive relative = Eio.Path.(t.fs / destination / relative) in
      List.iter [ ""; "manifests"; "blobs"; "batches" ] ~f:(fun relative ->
        require_nonmissing
          (archive (History_cold_catalog.archive_path ~workspace:t.workspace ~relative)));
      let changed = "verified history archive changed before publication" in
      List.iter staged.witnesses ~f:(fun (relative, witness) ->
        require_stamp (archive relative) witness ~message:changed);
      let catalog =
        Option.value
          plan.old_catalog
          ~default:
            { History_cold_catalog.destination
            ; manifests = Session_id.Map.empty
            ; blobs = String.Set.empty
            ; checkpoints = Int.Map.empty
            ; retired = []
            }
      in
      let checkpoints =
        List.fold
          staged.replacements
          ~init:catalog.checkpoints
          ~f:(fun checkpoints replacement ->
            let { source
                ; source_digest = _
                ; source_stamp
                ; checkpoint
                ; identity
                ; checkpoint_stamp
                ; locations = _
                }
              =
              replacement
            in
            let before = path t source.name in
            let after = path t (History_cold_catalog.checkpoint_path checkpoint) in
            require_stamp before source_stamp ~message:changed;
            require_stamp after checkpoint_stamp ~message:changed;
            History_segment.check_end
              ~identity:source.identity
              before
              ~expected_end:source.length
            |> Disk.unwrap;
            History_segment.check_end ~identity after ~expected_end:checkpoint.length
            |> Disk.unwrap;
            Map.set checkpoints ~key:source.number ~data:checkpoint)
      in
      let catalog =
        let manifests =
          Set.fold plan.sessions ~init:catalog.manifests ~f:(fun manifests session ->
            Map.add_exn manifests ~key:session ~data:staged.manifest)
        in
        let retired =
          List.fold
            staged.replacements
            ~init:catalog.retired
            ~f:(fun retired replacement ->
              let source = replacement.source in
              { History_cold_catalog.segment = source.number
              ; source_checkpoint = source.prior_checkpoint
              ; source = { digest = replacement.source_digest; length = source.length }
              ; manifest = staged.manifest
              }
              :: retired)
        in
        { catalog with
          manifests
        ; blobs = Set.union catalog.blobs plan.blobs_to_move
        ; checkpoints
        ; retired
        }
      in
      if not (Capture.contains_head t.current (Capture.head plan.capture))
      then Json.fail Conflict "history changed before archive publication";
      check_catalog t.current catalog;
      if
        Set.exists
          plan.blobs_to_move
          ~f:
            (has_hot_owner
               t.current
               ~cold_sessions:(History_cold_catalog.sessions catalog))
      then Json.fail Conflict "a newly committed history event needs a selected payload";
      let locations =
        List.fold
          staged.replacements
          ~init:t.current.locations
          ~f:(fun locations replacement ->
            let relative = History_cold_catalog.checkpoint_path replacement.checkpoint in
            List.fold replacement.locations ~init:locations ~f:(add_location ~relative))
      in
      let segment_bytes =
        List.fold
          staged.replacements
          ~init:t.current.segment_bytes
          ~f:(fun bytes replacement ->
            Map.remove bytes replacement.source.name
            |> Map.set
                 ~key:(History_cold_catalog.checkpoint_path replacement.checkpoint)
                 ~data:replacement.checkpoint.length)
      in
      (* Detached staging failures cannot fence ordinary workspace activity. A
         failure at this final durable catalog boundary requires owner recovery. *)
      persist_catalog t catalog;
      t.current <- install_catalog { t.current with segment_bytes } catalog ~locations;
      let reclaimed = ref 0 in
      let cleanup =
        Disk.protect (fun () ->
          List.iter staged.replacements ~f:(fun replacement ->
            let { source; checkpoint; _ } = replacement in
            Eio.Path.unlink (path t source.name);
            Platform.sync_directory (Disk.parent (path t source.name));
            reclaimed := !reclaimed + source.length - checkpoint.length))
      in
      Json.obj
        [ "manifest", Json.string staged.manifest
        ; ( "history_head"
          , Option.value_map (Capture.head t.current) ~default:`Null ~f:Json.string )
        ; "sessions", Json.int (Set.length plan.sessions)
        ; "commits", Json.int plan.estimate.commits
        ; "metadata_bytes", Json.int plan.estimate.metadata_bytes
        ; "reclaimed_bytes", Json.int !reclaimed
        ; ( "reclaim_error"
          , match cleanup with
            | Ok () -> `Null
            | Error error -> Problem.to_json error )
        ])
  ;;
end
