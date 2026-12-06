open Core

type session_state =
  { metadata : Session.t
  ; events : Session_event.t Int.Map.t
  ; by_client : Session_event.t String.Map.t
  ; upper_bound : int
  }

type inventory = (string * int) String.Map.t

module Capture = struct
  type t =
    { workspace : Id.Workspace.t
    ; head : string option
    ; sequence : int
    ; sessions : session_state Session_id.Map.t
    ; files : inventory
    ; metadata_bytes : int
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
      Option.equal String.equal t.head head
      || Map.mem t.files ("history/batches/" ^ digest ^ ".json")
  ;;

  let metadata_bytes t = t.metadata_bytes
  let file_count t = Map.length t.files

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

type t =
  { fs : Eio.Fs.dir_ty Eio.Path.t
  ; root : string
  ; workspace : Id.Workspace.t
  ; mutable current : Capture.t
  ; mutable receipts : (string * Jsonaf.t) String.Map.t
  ; mutable retained_bytes : int
  ; mutable head_bytes : string option
  ; mutable fenced : bool
  }

let path t relative = Eio.Path.(t.fs / t.root / relative)

let require_directories t =
  Disk.require_directory (path t "");
  Disk.require_directory (path t "blobs");
  match Eio.Path.kind ~follow:false (path t "history") with
  | `Not_found -> ()
  | `Directory ->
    (match Eio.Path.kind ~follow:false (path t "history/batches") with
     | `Not_found when t.current.sequence = 0 -> ()
     | _ -> Disk.require_directory (path t "history/batches"))
  | _ -> Json.fail Corrupt_store "history must be real directory"
;;

let require_unfenced t =
  if t.fenced
  then
    Json.fail Outcome_unknown "history owner fenced; reopen workspace before proceeding"
;;

let require_open t =
  require_unfenced t;
  (match Disk.protect (fun () -> require_directories t) with
   | Ok () -> ()
   | Error error ->
     t.fenced <- true;
     raise (Json.Decode_error error));
  let actual =
    match Eio.Path.kind ~follow:false (path t "history/HEAD.json") with
    | `Not_found -> None
    | `Regular_file -> Some (Disk.read (path t "history/HEAD.json"))
    | _ ->
      t.fenced <- true;
      Json.fail Conflict "history HEAD changed externally"
  in
  if not (Option.equal String.equal actual t.head_bytes)
  then (
    t.fenced <- true;
    Json.fail
      Conflict
      "history HEAD changed externally; reopen before mutation or capture")
;;

let check_digest digest =
  ignore
    (Disk.unwrap (Session_event.Blob_ref.create ~digest ~size_bytes:0)
     : Session_event.Blob_ref.t)
;;

let get_exn t session =
  match Map.find t.current.sessions session with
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

let lookup_receipt t ~key ~request_hash =
  Disk.protect (fun () ->
    require_open t;
    validate_receipt ~key ~request_hash;
    match Map.find t.receipts key with
    | None -> None
    | Some (hash, response) ->
      if not (String.equal hash request_hash)
      then Json.fail Idempotency_conflict "history key reused with different request";
      Some response)
;;

let verify_blob_at ~fs ~root ref_ =
  let digest, size =
    Blob.inspect Eio.Path.(fs / root / "blobs" / ref_.Session_event.Blob_ref.digest)
    |> Disk.unwrap
  in
  if (not (String.equal digest ref_.digest)) || size <> ref_.size_bytes
  then Json.fail Corrupt_store "history blob identity differs from metadata"
;;

let verify_blob t ref_ = verify_blob_at ~fs:t.fs ~root:t.root ref_

let blob_inventory event =
  List.map (Session_event.blob_references event) ~f:(fun ref_ ->
    "blobs/" ^ ref_.digest, ref_.digest, ref_.size_bytes)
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
    { capture with
      sessions = Map.set capture.sessions ~key:id ~data:state
    ; files = add_files capture.files (List.concat_map events ~f:blob_inventory)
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

let audit capture ~change ~key ~sequence ~digest =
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
  { capture with activity = entry :: capture.activity }
;;

let empty workspace =
  { Capture.workspace
  ; head = None
  ; sequence = 0
  ; sessions = Session_id.Map.empty
  ; files = String.Map.empty
  ; recent = []
  ; metadata_bytes = 0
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

let batch_name digest = "history/batches/" ^ digest ^ ".json"

let recover ~fs ~root ~workspace ~sequence ~head =
  let path relative = Eio.Path.(fs / root / relative) in
  let rec collect sequence head batches bytes_seen =
    if sequence = 0
    then (
      if Option.is_some head
      then Json.fail Corrupt_store "history chain extends below zero";
      batches, bytes_seen)
    else (
      match head with
      | None -> Json.fail Corrupt_store "history chain interrupted"
      | Some digest ->
        check_digest digest;
        let name = batch_name digest in
        let bytes = Disk.read_with_limit (path name) ~max_bytes:(4 * 1024 * 1024) in
        if not (String.equal digest (Json.hash bytes))
        then Json.fail Corrupt_store "history batch hash mismatch";
        let json =
          Json.parse bytes
          |> Disk.unwrap
          |> History_storage.Batch.of_json
          |> Disk.unwrap
          |> History_storage.Batch.to_json
        in
        if
          Json.integer (Json.field json "sequence") <> sequence
          || not
               (Id.Workspace.equal
                  workspace
                  (Id.Workspace.t_of_jsonaf (Json.field json "workspace_id")))
        then Json.fail Corrupt_store "history chain identity mismatch";
        let previous =
          match Json.field json "previous" with
          | `Null -> None
          | value -> Some (Json.text value)
        in
        let bytes_seen = bytes_seen + String.length bytes in
        if bytes_seen > Admission.Limit.maximum History_batch_bytes
        then Json.fail Corrupt_store "history metadata exceeds retained byte limit";
        let batch =
          ( digest
          , String.length bytes
          , Json.text (Json.field json "key")
          , Json.text (Json.field json "request_hash")
          , Json.field json "response"
          , decode_change (Json.field json "change") )
        in
        collect (sequence - 1) previous (batch :: batches) bytes_seen)
  in
  let batches, bytes_seen = collect sequence head [] 0 in
  let capture, receipts =
    List.fold
      batches
      ~init:(empty workspace, String.Map.empty)
      ~f:
        (fun
          (capture, receipts)
          (digest, byte_length, key, request_hash, response, change) ->
        validate_receipt ~key ~request_hash;
        if Map.mem receipts key then Json.fail Corrupt_store "duplicate history receipt";
        let recent = Capture.remember capture in
        let capture = apply capture change in
        validate_response capture ~change ~response;
        let capture =
          audit capture ~change ~key ~sequence:(capture.sequence + 1) ~digest
        in
        let capture =
          { capture with
            head = Some digest
          ; recent
          ; sequence = capture.sequence + 1
          ; files = add_files capture.files [ batch_name digest, digest, byte_length ]
          ; metadata_bytes = capture.metadata_bytes + byte_length
          }
        in
        capture, Map.add_exn receipts ~key ~data:(request_hash, response))
  in
  (* Many events can refer to the same content, including a payload reused as
     searchable text. The inventory already rejected inconsistent sizes. *)
  Map.iteri capture.files ~f:(fun ~key:name ~data:(digest, size_bytes) ->
    if String.is_prefix name ~prefix:"blobs/"
    then
      verify_blob_at
        ~fs
        ~root
        (Session_event.Blob_ref.create ~digest ~size_bytes |> Disk.unwrap));
  let validated_text = String.Hash_set.create () in
  Map.iter capture.sessions ~f:(fun state ->
    Map.iter state.events ~f:(fun event ->
      Option.iter (Session_event.searchable_text event) ~f:(fun ref_ ->
        if not (Hash_set.mem validated_text ref_.digest)
        then (
          History_text.validate (path ("blobs/" ^ ref_.digest)) |> Disk.unwrap;
          Hash_set.add validated_text ref_.digest))));
  capture, receipts, bytes_seen
;;

let open_existing ~fs ~root ~workspace =
  Disk.protect (fun () ->
    Disk.absolute root;
    let t =
      { fs
      ; root
      ; workspace
      ; current = empty workspace
      ; receipts = String.Map.empty
      ; retained_bytes = 0
      ; head_bytes = None
      ; fenced = false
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
          t.head_bytes <- Some head_bytes;
          let capture, receipts, retained_bytes =
            recover ~fs:t.fs ~root:t.root ~workspace:t.workspace ~sequence ~head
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
          t.receipts <- receipts;
          t.retained_bytes <- retained_bytes
        | _ -> Json.fail Corrupt_store "history HEAD must be regular file")
     | _ -> Json.fail Corrupt_store "history must be real directory");
    t)
;;

let last_committed_head t = Capture.head t.current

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
         let json =
           Json.parse (Disk.read Eio.Path.(fs / root / batch_name digest)) |> Disk.unwrap
         in
         let sequence = Json.integer (Json.field json "sequence") in
         let capture, _, _ =
           recover ~fs ~root ~workspace:(Capture.workspace current) ~sequence ~head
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
    (get_exn t session).metadata)
;;

(* Verification is local to one append on the serialized storage owner. An
   existing orphan may come from an interrupted write. Verify and synchronize
   it before treating its name as durable. *)
let install_blob t verified (ref_ : Session_event.Blob_ref.t) ~inline =
  let digest = ref_.digest in
  match Map.find !verified digest with
  | Some size ->
    if size <> ref_.size_bytes
    then Json.fail Corrupt_store "inconsistent history blob size"
  | None ->
    let name = "blobs/" ^ digest in
    let destination = path t name in
    (match inline, Eio.Path.kind ~follow:false destination with
     | Some bytes, `Not_found -> Disk.write_new destination bytes
     | _, `Regular_file ->
       verify_blob t ref_;
       if not (Map.mem t.current.files name)
       then (
         Disk.sync_existing destination;
         Platform.sync_directory (path t "blobs"))
     | None, `Not_found -> verify_blob t ref_
     | _ -> Json.fail Corrupt_store "history blob destination is unsafe");
    verified := Map.set !verified ~key:digest ~data:ref_.size_bytes
;;

let commit t ~key ~request_hash ~change ~response =
  require_open t;
  let sequence = t.current.sequence + 1 in
  if sequence > Admission.Limit.maximum History_commits
  then
    raise
      (Json.Decode_error
         (Admission.refusal
            History_commits
            ~used:t.current.sequence
            ~attempted:sequence
            ~kind:Blocked));
  let decoded = decode_change change in
  let candidate = apply t.current decoded in
  validate_response candidate ~change:decoded ~response;
  let json =
    History_storage.Batch.create
      ~workspace:t.workspace
      ~sequence
      ~previous:t.current.head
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
  if t.retained_bytes + String.length bytes > Admission.Limit.maximum History_batch_bytes
  then
    raise
      (Json.Decode_error
         (Admission.refusal
            History_batch_bytes
            ~used:t.retained_bytes
            ~attempted:(t.retained_bytes + String.length bytes)
            ~kind:Blocked));
  let digest = Json.hash bytes in
  let candidate = audit candidate ~change:decoded ~key ~sequence ~digest in
  let candidate =
    { candidate with
      head = Some digest
    ; recent = Capture.remember t.current
    ; sequence
    ; metadata_bytes = candidate.metadata_bytes + String.length bytes
    ; files = add_files candidate.files [ batch_name digest, digest, String.length bytes ]
    }
  in
  t.fenced <- true;
  Disk.ensure_directory (path t "history");
  Disk.ensure_directory (path t "history/batches");
  let batch = path t (batch_name digest) in
  (match Eio.Path.kind ~follow:false batch with
   | `Not_found -> Disk.write_new batch bytes
   | `Regular_file ->
     if not (String.equal bytes (Disk.read batch))
     then Json.fail Corrupt_store "orphan history batch differs";
     Disk.sync_existing batch;
     Platform.sync_directory (path t "history/batches")
   | _ -> Json.fail Corrupt_store "history batch path unsafe");
  Disk.replace (path t "history/HEAD.json") (Capture.head_bytes candidate);
  t.head_bytes <- Some (Capture.head_bytes candidate);
  t.current <- candidate;
  t.receipts <- Map.add_exn t.receipts ~key ~data:(request_hash, response);
  t.retained_bytes <- t.retained_bytes + String.length bytes;
  t.fenced <- false;
  response
;;

let response fields = Json.obj (("durable", `True) :: fields)

let create t metadata ~key ~request_hash =
  Disk.protect (fun () ->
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
          (response [ "session", Session.to_json metadata; "through", Json.int 0 ]))
;;

let archive t ~session ~key ~request_hash =
  Disk.protect (fun () ->
    match Disk.unwrap (lookup_receipt t ~key ~request_hash) with
    | Some response -> response
    | None ->
      let metadata = Session.archive (get_exn t session).metadata in
      commit
        t
        ~key
        ~request_hash
        ~change:
          (Json.obj
             [ "kind", Json.string "archive"
             ; "session_id", Session_id.jsonaf_of_t session
             ])
        ~response:(response [ "session", Session.to_json metadata ]))
;;

let append t ~session ~actor ?run ?now_unix_ms ~inputs ~key ~request_hash () =
  Disk.protect (fun () ->
    match Disk.unwrap (lookup_receipt t ~key ~request_hash) with
    | Some response -> response
    | None ->
      if not (String.is_prefix key ~prefix:(Id.Actor.to_string actor ^ ":"))
      then Json.fail Invalid_argument "history key must be actor scoped";
      let state = get_exn t session in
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
      let seen = ref state.by_client in
      let upper_bound = ref state.upper_bound in
      let pending = ref [] in
      (* Validate all conflicts and references before any IO. *)
      List.iter inputs ~f:(fun input ->
        let id = Session_event.Input.client_id input in
        match Map.find !seen id with
        | Some event ->
          if
            not
              (String.equal
                 (Session_event.identity_hash event)
                 (Session_event.Input.identity_hash input))
          then
            Json.fail Idempotency_conflict "client event ID reused with changed content"
        | None ->
          incr upper_bound;
          let ref_ =
            Session.Event_ref.create ~session ~sequence:!upper_bound |> Disk.unwrap
          in
          let event =
            Session_event.commit input ~ref_ ~actor ~run ~install:(function
              | Session_event.Content.Inline bytes ->
                Session_event.Blob_ref.create
                  ~digest:(Json.hash bytes)
                  ~size_bytes:(String.length bytes)
                |> Disk.unwrap
              | Session_event.Content.Blob ref_ -> ref_)
          in
          seen := Map.add_exn !seen ~key:id ~data:event;
          pending := (input, event) :: !pending);
      let verified = ref String.Map.empty in
      let install content ref_ =
        let inline =
          match content with
          | Session_event.Content.Inline bytes -> Some bytes
          | Blob _ -> None
        in
        install_blob t verified ref_ ~inline
      in
      let events =
        List.rev_map !pending ~f:(fun (input, event) ->
          List.iter
            (Session_event.attachments event)
            ~f:(install_blob t verified ~inline:None);
          install (Session_event.Input.payload input) (Session_event.payload event);
          Option.iter (Session_event.Input.searchable_text input) ~f:(fun content ->
            let ref_ = Option.value_exn (Session_event.searchable_text event) in
            install content ref_;
            (* Input.create has already validated inline text. For references
               only the stored bytes can establish UTF-8 validity. *)
            match content with
            | Inline _ -> ()
            | Blob _ ->
              History_text.validate (path t ("blobs/" ^ ref_.digest)) |> Disk.unwrap);
          event)
      in
      let refs =
        List.map inputs ~f:(fun input ->
          Session_event.ref_ (Map.find_exn !seen (Session_event.Input.client_id input))
          |> Session.Event_ref.to_json)
      in
      commit
        t
        ~key
        ~request_hash
        ~change:
          (Json.obj
             [ "kind", Json.string "append"
             ; "session_id", Session_id.jsonaf_of_t session
             ; "actor", Id.Actor.jsonaf_of_t actor
             ; "run", Option.value_map run ~default:`Null ~f:Id.Run.jsonaf_of_t
             ; ( "committed_at_unix_ms"
               , Option.value_map now_unix_ms ~default:`Null ~f:Json.int64 )
             ; "events", `Array (List.map events ~f:Session_event.to_json)
             ])
        ~response:
          (response
             [ "session_id", Session_id.jsonaf_of_t session
             ; "through", Json.int !upper_bound
             ; "events", `Array refs
             ]))
;;

let read_blob_range t ref_ ~offset ~length =
  Disk.protect (fun () ->
    require_open t;
    verify_blob t ref_;
    Blob.read_range
      (path t ("blobs/" ^ ref_.Session_event.Blob_ref.digest))
      ~offset
      ~length
    |> Disk.unwrap)
;;

let read_capture_blob capture ~fs ~root ref_ ~offset ~length =
  Disk.protect (fun () ->
    (match
       Map.find capture.Capture.files ("blobs/" ^ ref_.Session_event.Blob_ref.digest)
     with
     | Some (digest, size) when String.equal digest ref_.digest && size = ref_.size_bytes
       -> ()
     | None | Some _ -> Json.fail Not_found "blob is outside immutable history capture");
    let path = Eio.Path.(fs / root / "blobs" / ref_.digest) in
    let digest, size, bytes =
      File_content.inspect_range
        path
        ~max_bytes:Resource.max_blob_bytes
        ~expected_size:ref_.size_bytes
        ~offset
        ~length
      |> Disk.unwrap
    in
    if (not (String.equal digest ref_.digest)) || size <> ref_.size_bytes
    then Json.fail Corrupt_store "capture blob digest mismatch";
    bytes, size)
;;

let cached_admission t =
  Json.decode (fun () ->
    if t.fenced
    then
      Json.fail
        Outcome_unknown
        "history owner fenced; reopen workspace before health capture";
    [ Admission.create History_commits ~used:t.current.sequence |> Disk.unwrap
    ; Admission.create History_batch_bytes ~used:t.retained_bytes |> Disk.unwrap
    ])
;;

let admission t =
  Disk.protect (fun () ->
    require_open t;
    cached_admission t |> Disk.unwrap)
;;
