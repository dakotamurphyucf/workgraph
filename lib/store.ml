open Core

type receipt =
  { request_hash : string
  ; response : Jsonaf.t
  }

type native_blob =
  { location : File_content.Location.t
  ; size : int
  }

type t =
  { fs : Eio.Fs.dir_ty Eio.Path.t
  ; root : string
  ; workspace : Id.Workspace.t
  ; capacity : Admission.Profile.t
  ; cache_generation : int
  ; lock : Eio.File.rw_ty Eio.Resource.t
  ; history : Session_store.t
  ; search_prefixes : Resource_prefix_cache.t
  ; mutable heartbeats : Heartbeat.t option
  ; uploads : Upload.t
  ; mutable head : string option
  ; mutable head_bytes : string
  ; base_head_bytes : string
  ; mutable sequence : int
  ; mutable receipts : receipt String.Map.t
  ; mutable transactions : (string * string) list
  ; mutable journal : Planning_journal.t option
  ; native_blobs : native_blob String.Map.t ref
  ; mutable committed_blobs : int String.Map.t
  ; mutable descriptor_bytes : string
  ; mutable retained_bytes : int
  ; mutable closed : bool
  ; mutable fenced : bool
  }

type commit_member =
  { name : string
  ; digest : string
  ; bytes : string
  ; blobs : (string * string) list
  ; required_blobs : (string * int option) list
  }

type commit_group =
  { store_generation : int
  ; workspace_id : Id.Workspace.t
  ; capacity : Admission.Profile.t
  ; base_sequence : int
  ; base_retained_bytes : int
  ; limits : Planning_group_limits.t
  ; history_capture : (Session_store.Capture.t, Problem.t) Result.t
  ; last_sequence : int
  ; last_digest : string option
  ; candidate_receipts : receipt String.Map.t
  ; members_rev : commit_member list
  ; member_count : int
  ; total_bytes : int
  ; inline_bytes : int
  }

type group_add_error =
  | Group_full
  | Transaction_rejected of Problem.t

let next_cache_generation = Atomic.make 0
let cache_generation t = t.cache_generation
let root t = t.root
let head t = t.head
let known_history_head t = Session_store.last_committed_head t.history
let known_history_sequence t = Session_store.last_committed_sequence t.history

let has_ancestor t ~digest =
  let suffix = "-" ^ digest ^ ".json" in
  List.exists t.transactions ~f:(fun (name, _) -> String.is_suffix name ~suffix)
;;

let receipt t ~key = Map.find t.receipts key

let lookup_receipt t ~key =
  if t.closed || t.fenced
  then Error (Problem.create Outcome_unknown "recover workspace before receipt lookup")
  else Ok (receipt t ~key)
;;

let path t relative = Eio.Path.(t.fs / t.root / relative)

let require_open t =
  if t.closed then Json.fail Workspace_closed "workspace is closed";
  if t.fenced then Json.fail Outcome_unknown "workspace requires close and recovery"
;;

let require_storage_directories t =
  require_open t;
  match
    Disk.protect (fun () ->
      List.iter [ ""; "transactions"; "blobs"; ".local" ] ~f:(fun relative ->
        Disk.require_directory (path t relative)))
  with
  | Ok () -> ()
  | Error error ->
    t.fenced <- true;
    raise (Json.Decode_error error)
;;

let head_json sequence digest =
  Storage.Head.create ~sequence ~digest |> Disk.unwrap |> Storage.Head.to_json
;;

type existing_descriptor =
  | Current of Storage.Descriptor.t
  | Released_v6 of Storage.Descriptor.t

let descriptor_of_existing = function
  | Current descriptor | Released_v6 descriptor -> descriptor
;;

let read_existing_descriptor file =
  let bytes = Disk.read file in
  let json = Json.parse bytes |> Disk.unwrap in
  let source =
    match Storage.Descriptor.of_json json with
    | Ok descriptor -> Current descriptor
    | Error
        { kind = Unsupported_version
        ; details = Some (Version { observed = Some "6"; _ })
        ; _
        } -> Released_v6 (Storage.Descriptor.released_v6_of_json json |> Disk.unwrap)
    | Error error -> raise (Json.Decode_error error)
  in
  source, bytes
;;

let close t =
  if not t.closed
  then (
    t.closed <- true;
    Resource_prefix_cache.clear t.search_prefixes;
    Eio.Resource.close t.lock)
;;

let create ~fs ~root ~workspace ~name ~creation_token =
  Disk.protect (fun () ->
    Disk.absolute root;
    if
      String.length creation_token <> 64
      || not
           (String.for_all creation_token ~f:(fun c ->
              Char.is_digit c || Char.(c >= 'a' && c <= 'f')))
    then Json.fail Invalid_argument "invalid creation token";
    ignore (State.empty ~workspace ~name |> Disk.unwrap : State.t);
    let root_path = Eio.Path.(fs / root) in
    let marker =
      Json.canonical
        (Json.obj
           [ "token", Json.string creation_token
           ; "workspace_id", Id.Workspace.jsonaf_of_t workspace
           ; "name", Json.string name
           ])
    in
    let descriptor =
      Storage.Descriptor.create ~workspace ~name
      |> Disk.unwrap
      |> Storage.Descriptor.to_json
      |> Json.canonical
    in
    let sync_parent () =
      match Eio.Path.split root_path with
      | Some (parent, _) -> Platform.sync_directory parent
      | None -> assert false
    in
    (match Eio.Path.kind ~follow:false root_path with
     | `Directory ->
       List.iter [ "transactions"; "blobs"; ".local" ] ~f:(fun relative ->
         Disk.require_directory Eio.Path.(root_path / relative));
       (match
          Eio.Path.kind ~follow:false Eio.Path.(root_path / ".local" / "creation.json")
        with
        | `Regular_file -> ()
        | _ -> Json.fail Conflict "workspace root belongs to another creation");
       if
         not
           (String.equal
              (Disk.read Eio.Path.(root_path / ".local" / "creation.json"))
              marker)
       then Json.fail Conflict "workspace root belongs to another creation";
       let installed, _ =
         read_existing_descriptor Eio.Path.(root_path / "workspace.json")
       in
       let installed = descriptor_of_existing installed in
       if
         not
           (Id.Workspace.equal (Storage.Descriptor.workspace installed) workspace
            && String.equal (Storage.Descriptor.name installed) name)
       then Json.fail Conflict "workspace root belongs to another creation";
       sync_parent ()
     | `Not_found ->
       (* The durable registry intent owns this token-specific stage. It is never
          opened as a workspace before the complete directory is installed. *)
       let stage = Eio.Path.(fs / (root ^ ".initializing-" ^ creation_token)) in
       Disk.ensure_directory stage;
       List.iter [ "transactions"; "blobs"; ".local" ] ~f:(fun name ->
         Disk.ensure_directory Eio.Path.(stage / name));
       Disk.replace Eio.Path.(stage / "workspace.json") descriptor;
       Disk.replace Eio.Path.(stage / "HEAD.json") (Json.canonical (head_json 0 None));
       Disk.replace Eio.Path.(stage / ".gitignore") ".local/\n";
       Disk.replace Eio.Path.(stage / ".local" / "creation.json") marker;
       Platform.sync_directory stage;
       Platform.rename_exclusive ~src:stage ~dst:root_path;
       sync_parent ()
     | _ -> Json.fail Conflict "workspace root already exists");
    ())
;;

let filename sequence digest = sprintf "%012d-%s.json" sequence digest

let check_digest digest =
  if
    String.length digest <> 64
    || not
         (String.for_all digest ~f:(fun c ->
            Char.is_digit c || Char.(c >= 'a' && c <= 'f')))
  then Json.fail Corrupt_store "invalid digest"
;;

let verify_loose_blob t ~digest ~size_bytes =
  check_digest digest;
  let actual, size = Blob.inspect (path t ("blobs/" ^ digest)) |> Disk.unwrap in
  if not (String.equal actual digest) then Json.fail Corrupt_store "blob digest mismatch";
  Option.iter size_bytes ~f:(fun expected ->
    if not (Int.equal expected size)
    then Json.fail Corrupt_store "blob size differs from metadata");
  size
;;

let native_blob (object_ : History_segment.location) =
  let location =
    File_content.Location.extent
      ~relative:Planning_journal.segment_name
      ~offset:object_.offset
      ~length:object_.length
    |> Disk.unwrap
  in
  { location; size = object_.length }
;;

let read_native_blob t blob ~digest ~offset ~length =
  let actual, size, bytes =
    File_content.Location.inspect_range
      blob.location
      ~root:(path t "")
      ~max_bytes:Resource.max_blob_bytes
      ~expected_size:blob.size
      ~offset
      ~length
    |> Disk.unwrap
  in
  if not (String.equal digest actual) then Json.fail Corrupt_store "blob digest mismatch";
  bytes, size
;;

let read_blob t ~digest =
  Disk.protect (fun () ->
    require_storage_directories t;
    let native = Map.find !(t.native_blobs) digest in
    let size =
      match native with
      | Some blob -> blob.size
      | None -> verify_loose_blob t ~digest ~size_bytes:None
    in
    if size > 65_536
    then
      Json.fail
        Invalid_argument
        "resource.read is limited to 65536 bytes (64KiB); use resource.read_text for \
         text ranges, resource.read_chunk for binary, or CLI resource download";
    let bytes =
      match native with
      | Some blob -> fst (read_native_blob t blob ~digest ~offset:0 ~length:size)
      | None -> Disk.read (path t ("blobs/" ^ digest))
    in
    if
      not
        (Uutf.String.fold_utf_8
           (fun valid _ -> function
              | `Uchar _ -> valid
              | `Malformed _ -> false)
           true
           bytes)
    then Json.fail Invalid_argument "resource is not UTF-8; use resource.read_chunk";
    bytes)
;;

let read_blob_range t ~digest ~offset ~length =
  Disk.protect (fun () ->
    require_storage_directories t;
    check_digest digest;
    match Map.find !(t.native_blobs) digest with
    | Some blob -> read_native_blob t blob ~digest ~offset ~length
    | None -> Blob.read_range (path t ("blobs/" ^ digest)) ~offset ~length |> Disk.unwrap)
;;

let capture_search_texts t ~resources =
  Disk.protect (fun () ->
    if not (List.is_empty resources) then require_storage_directories t;
    let module Cache = Resource_prefix_cache in
    let packed_path = path t Planning_journal.segment_name in
    let packed_stamp = lazy (Cache.Stamp.read packed_path) in
    let read_packed = ref false in
    let require_same_stamp source_path before =
      if not (Cache.Stamp.equal before (Cache.Stamp.read source_path))
      then Json.fail Corrupt_store "resource text file changed during extraction"
    in
    let prefix digest ~max_bytes =
      check_digest digest;
      let native = Map.find !(t.native_blobs) digest in
      let source, stamp =
        match native with
        | Some _ -> Cache.Packed, Lazy.force packed_stamp
        | None -> Cache.Loose, Cache.Stamp.read (path t ("blobs/" ^ digest))
      in
      let remember prefix =
        Cache.add t.search_prefixes ~source ~digest ~max_bytes ~stamp prefix;
        prefix
      in
      match Cache.find t.search_prefixes ~source ~digest ~max_bytes ~stamp, native with
      | Current prefix, _ -> prefix
      | Changed prefix, Some blob ->
        read_packed := true;
        (* The current bytes must still match the extent digest before reusing
           a derived prefix across a journal change. *)
        ignore (read_native_blob t blob ~digest ~offset:0 ~length:0 : string * int);
        remember prefix
      | Miss, Some blob ->
        read_packed := true;
        let bytes, total_bytes =
          read_native_blob t blob ~digest ~offset:0 ~length:max_bytes
        in
        remember (Cache.Prefix.create ~bytes ~total_bytes)
      | (Changed _ | Miss), None ->
        let blob_path = path t ("blobs/" ^ digest) in
        let bytes, total_bytes =
          Blob.read_range blob_path ~offset:0 ~length:max_bytes |> Disk.unwrap
        in
        require_same_stamp blob_path stamp;
        remember (Cache.Prefix.create ~bytes ~total_bytes)
    in
    let rec load remaining acc = function
      | [] -> List.rev acc
      | _ when remaining <= 0 -> List.rev acc
      | resource :: rest ->
        let version = Resource.get_version resource ~revision:None in
        let prefix = prefix version.digest ~max_bytes:(Int.min 65_536 remaining) in
        Option.iter version.size_bytes ~f:(fun expected ->
          if not (Int.equal expected (Cache.Prefix.total_bytes prefix))
          then Json.fail Corrupt_store "resource text size changed");
        let extracted =
          { Search.Text.Capture.id = resource.id
          ; version = version.revision
          ; digest = version.digest
          ; indexed_outcome = Cache.Prefix.indexed_outcome prefix
          }
        in
        load (remaining - Cache.Prefix.bytes_read prefix) (extracted :: acc) rest
    in
    let extracted = load (1024 * 1024) [] (List.take resources 32) in
    if !read_packed then require_same_stamp packed_path (Lazy.force packed_stamp);
    Search.Text.Capture.of_indexed_texts extracted)
;;

let extract_search_texts t ~resources =
  Result.map (capture_search_texts t ~resources) ~f:Search.Text.Capture.texts
;;

let with_uploads t f =
  Disk.protect (fun () ->
    if t.closed || t.fenced
    then Json.fail Workspace_closed "workspace unavailable for uploads";
    require_storage_directories t;
    f t.uploads |> Disk.unwrap)
;;

let begin_upload t ~now_unix_ms ~id ~actor ~size_bytes ~digest =
  with_uploads t (fun uploads ->
    Upload.begin_upload uploads ~id ~actor ~now_unix_ms ~size_bytes ~digest)
;;

let upload_chunk t ~now_unix_ms ~id ~actor ~offset ~bytes =
  with_uploads t (fun uploads ->
    Upload.chunk uploads ~id ~actor ~now_unix_ms ~offset ~bytes)
;;

let upload_status t ~id ~actor =
  with_uploads t (fun uploads -> Upload.status uploads ~id ~actor)
;;

let list_uploads t ~now_unix_ms =
  with_uploads t (fun uploads -> Ok (Upload.list uploads ~now_unix_ms))
;;

let abort_upload t ~id ~actor =
  with_uploads t (fun uploads -> Upload.abort uploads ~id ~actor)
;;

let finish_upload t ~id ~actor =
  with_uploads t (fun uploads ->
    Session_store.with_blob_installation t.history ~f:(fun () ->
      Upload.finish uploads ~id ~actor ~blobs:(path t "blobs")))
;;

let forget_upload t ~id = Upload.forget t.uploads ~id

let validate_domain_history state capture =
  State.validate_history
    state
    ~session_exists:(fun id -> Option.is_some (Session_store.Capture.session capture id))
    ~event_exists:(fun ref_ -> Result.is_ok (Session_store.Capture.event capture ref_))
  |> Disk.unwrap
;;

let validate_history_state state capture =
  let sessions = Session_store.Capture.sessions capture in
  List.iter sessions ~f:(fun session ->
    State.validate_targets state (Session.scopes session) |> Disk.unwrap;
    List.iter
      (Session_store.Capture.events capture ~session:(Session.id session))
      ~f:(fun event ->
        List.iter (Session_event.resource_versions event) ~f:(fun reference ->
          ignore
            (State.resource_version state reference.id ~revision:(Some reference.revision)
             |> Disk.unwrap
             : Resource.Version.t))));
  validate_domain_history state capture
;;

type replay =
  { state : State.t
  ; sequence : int
  ; head : string option
  ; receipts : receipt String.Map.t
  ; transactions : (string * string) list
  ; retained_bytes : int
  }

let replay_transaction (replay : replay) ~defer_search_index ~digest ~bytes tx =
  let sequence = Storage.Transaction.sequence tx in
  if
    sequence <> replay.sequence + 1
    || (not (Option.equal String.equal (Storage.Transaction.previous tx) replay.head))
    || not
         (Id.Workspace.equal
            (Storage.Transaction.workspace tx)
            (State.workspace replay.state))
  then Json.fail Corrupt_store "planning journal transaction lineage mismatch";
  let retained_bytes = replay.retained_bytes + String.length bytes in
  if retained_bytes > Admission.Limit.ceiling Planning_transaction_bytes
  then Json.fail Corrupt_store "retained transaction bytes exceed storage safety ceiling";
  let key = Storage.Transaction.key tx in
  if Map.mem replay.receipts key then Json.fail Corrupt_store "duplicate mutation receipt";
  let receipt =
    { request_hash = Storage.Transaction.request_hash tx
    ; response = Storage.Transaction.response tx
    }
  in
  let state =
    State.replay_validated
      ~defer_search_index
      replay.state
      (Storage.Transaction.validated_events tx)
    |> Disk.unwrap
  in
  { state
  ; sequence
  ; head = Some digest
  ; receipts = Map.set replay.receipts ~key ~data:receipt
  ; transactions = (filename sequence digest, bytes) :: replay.transactions
  ; retained_bytes
  }
;;

let require_blob_size actual = function
  | Some expected when actual <> expected ->
    Json.fail Corrupt_store "blob size differs from metadata"
  | _ -> ()
;;

let replay_frame replay native ~defer_search_index ~known_blobs frame =
  let batches, blobs =
    List.partition_tf frame ~f:(fun ((entry : History_segment.location), _) ->
      History_segment.equal_kind entry.kind Batch)
  in
  if
    List.length batches > Planning_group_limits.maximum_members
    || List.sum (module Int) batches ~f:(fun (_, bytes) -> String.length bytes)
       > Planning_group_limits.maximum_transaction_bytes
  then Json.fail Corrupt_store "planning journal frame exceeds transaction bounds";
  let referenced = String.Hash_set.create () in
  let blobs =
    List.map blobs ~f:(fun ((entry : History_segment.location), _) ->
      if Hash_set.mem known_blobs entry.digest
      then Json.fail Corrupt_store "planning journal repeats a committed blob";
      entry.digest, native_blob entry)
    |> String.Map.of_alist_exn
  in
  let replay =
    List.fold
      batches
      ~init:replay
      ~f:(fun replay ((entry : History_segment.location), bytes) ->
        let json = Json.parse bytes |> Disk.unwrap in
        if not (String.equal bytes (Json.canonical json))
        then Json.fail Corrupt_store "planning journal transaction is not canonical";
        let tx = Storage.Transaction.of_json json |> Disk.unwrap in
        List.iter
          (Json.list (Json.field (Storage.Transaction.events tx) "changes"))
          ~f:(function
            | `Array (`String "Resource_changed" :: _) as value ->
              (match Planning_state.Event.t_of_jsonaf value with
               | Resource_changed (Published { version; _ }) ->
                 Hash_set.add known_blobs version.digest;
                 Option.iter (Map.find blobs version.digest) ~f:(fun blob ->
                   require_blob_size blob.size version.size_bytes;
                   Hash_set.add referenced version.digest)
               | _ -> ())
            | _ -> ());
        replay_transaction replay ~defer_search_index ~digest:entry.digest ~bytes tx)
  in
  let native =
    Map.fold blobs ~init:native ~f:(fun ~key ~data native ->
      if not (Hash_set.mem referenced key)
      then Json.fail Corrupt_store "planning journal contains an unreferenced blob";
      Map.set native ~key ~data)
  in
  replay, native
;;

let open_writer_lock ~sw root_path =
  (match Eio.Path.kind ~follow:false root_path with
   | `Directory -> ()
   | _ -> Json.fail Invalid_argument "workspace root must be a directory");
  (* Reject unsupported roots before creating a writer lock. The caller reloads
     the descriptor under the acquired lock. *)
  ignore
    (read_existing_descriptor Eio.Path.(root_path / "workspace.json")
     : existing_descriptor * string);
  Disk.ensure_directory Eio.Path.(root_path / ".local");
  let lock_path = Eio.Path.(root_path / ".local/writer.lock") in
  (match Eio.Path.kind ~follow:false lock_path with
   | `Not_found | `Regular_file -> ()
   | _ -> Json.fail Conflict "invalid lock file");
  let lock = Eio.Path.open_out ~sw ~create:(`If_missing 0o600) lock_path in
  let acquired = ref false in
  Exn.protect
    ~finally:(fun () -> if not !acquired then Eio.Resource.close lock)
    ~f:(fun () ->
      if not (Platform.lock_exclusive lock)
      then Json.fail Conflict "workspace already open by another writer";
      acquired := true;
      lock)
;;

let require_released_v6_layout root_path =
  if
    List.exists (Eio.Path.read_dir root_path) ~f:(fun name ->
      String.is_prefix name ~prefix:"planning.journal.v1.")
  then Json.fail Corrupt_store "released workspace cannot contain a planning journal";
  let history = Eio.Path.(root_path / "history") in
  match Eio.Path.kind ~follow:false history with
  | `Not_found -> ()
  | `Directory ->
    let has_cold_catalog =
      match
        Eio.Path.kind ~follow:false Eio.Path.(root_path / History_cold_catalog.marker)
      with
      | `Not_found -> false
      | _ -> true
    in
    if
      has_cold_catalog
      || List.exists (Eio.Path.read_dir history) ~f:(fun name ->
        String.is_prefix name ~prefix:"journal.v1.")
    then Json.fail Corrupt_store "released workspace cannot contain native history"
  | _ -> Json.fail Corrupt_store "history must be a real directory"
;;

let replay_existing_locked
      ~defer_search_index
      ~fs
      ~root
      ~root_path
      ~lock
      ~source
      ~descriptor_bytes
  =
  (match source with
   | Current _ -> ()
   | Released_v6 _ -> require_released_v6_layout root_path);
  (* Git does not retain empty directories. Recreate missing canonical
     directories while locked, but never follow a substituted symlink. *)
  List.iter [ "transactions"; "blobs" ] ~f:(fun relative ->
    let directory = Eio.Path.(root_path / relative) in
    match Eio.Path.kind ~follow:false directory with
    | `Not_found -> Disk.ensure_directory directory
    | _ -> Disk.require_directory directory);
  let descriptor = descriptor_of_existing source in
  let workspace = Storage.Descriptor.workspace descriptor in
  let name = Storage.Descriptor.name descriptor in
  let capacity = Storage.Descriptor.capacity descriptor in
  let base_head_bytes = Disk.read Eio.Path.(root_path / "HEAD.json") in
  let stored_head =
    Json.parse base_head_bytes |> Disk.unwrap |> Storage.Head.of_json |> Disk.unwrap
  in
  let sequence = Storage.Head.sequence stored_head in
  let head = Storage.Head.digest stored_head in
  let rec walk sequence digest total_bytes acc =
    match sequence, digest with
    | 0, None -> acc
    | sequence, Some digest when sequence > 0 ->
      check_digest digest;
      let name = filename sequence digest in
      let bytes = Disk.read Eio.Path.(root_path / "transactions" / name) in
      let total_bytes = total_bytes + String.length bytes in
      if total_bytes > Admission.Limit.ceiling Planning_transaction_bytes
      then
        Json.fail Corrupt_store "retained transaction bytes exceed storage safety ceiling";
      if not (String.equal (Json.hash bytes) digest)
      then Json.fail Corrupt_store "transaction digest mismatch";
      let tx =
        Json.parse bytes |> Disk.unwrap |> Storage.Transaction.of_json |> Disk.unwrap
      in
      if not (Id.Workspace.equal workspace (Storage.Transaction.workspace tx))
      then Json.fail Corrupt_store "transaction belongs to another workspace";
      if Storage.Transaction.sequence tx <> sequence
      then Json.fail Corrupt_store "transaction sequence mismatch";
      let previous = Storage.Transaction.previous tx in
      walk (sequence - 1) previous total_bytes ((digest, bytes, tx) :: acc)
    | _ -> Json.fail Corrupt_store "invalid head chain"
  in
  let transactions = walk sequence head 0 [] in
  let loose_replay =
    List.fold
      transactions
      ~init:
        { state = State.empty_with_capacity ~capacity ~workspace ~name |> Disk.unwrap
        ; sequence = 0
        ; head = None
        ; receipts = String.Map.empty
        ; transactions = []
        ; retained_bytes = 0
        }
      ~f:(fun replay (digest, bytes, tx) ->
        replay_transaction replay ~defer_search_index ~digest ~bytes tx)
  in
  let replay = ref loose_replay in
  let native_blobs = ref String.Map.empty in
  let known_blobs = String.Hash_set.of_list (State.blob_digests loose_replay.state) in
  let journal =
    Planning_journal.recover
      ~root:root_path
      ~workspace
      ~base_head:base_head_bytes
      ~f:(fun frame ->
        let current, native =
          replay_frame !replay !native_blobs ~defer_search_index ~known_blobs frame
        in
        replay := current;
        native_blobs := native)
    |> Disk.unwrap
  in
  let current = !replay in
  let state = current.state in
  let t =
    { fs
    ; root
    ; workspace
    ; capacity
    ; cache_generation = Atomic.fetch_and_add next_cache_generation 1
    ; lock
    ; history =
        Session_store.open_with_capacity
          ~capacity
          ~fs
          ~root
          ~workspace
          ~planning_blob_location:(fun ~digest ->
            Option.map (Map.find !native_blobs digest) ~f:(fun blob -> blob.location))
        |> Disk.unwrap
    ; search_prefixes = Resource_prefix_cache.create ()
    ; heartbeats = None
    ; uploads =
        Upload.create_with_capacity
          ~capacity
          ~directory:Eio.Path.(root_path / ".local/uploads")
    ; head = current.head
    ; head_bytes = Json.canonical (head_json current.sequence current.head)
    ; base_head_bytes
    ; sequence = current.sequence
    ; receipts = current.receipts
    ; transactions = current.transactions
    ; journal
    ; native_blobs
    ; committed_blobs = String.Map.empty
    ; descriptor_bytes
    ; retained_bytes = current.retained_bytes
    ; closed = false
    ; fenced = false
    }
  in
  let verified = ref String.Map.empty in
  List.iter (State.blob_references state) ~f:(fun (digest, size_bytes) ->
    match Map.find !verified digest with
    | Some size -> require_blob_size size size_bytes
    | None ->
      let size =
        match Map.find !native_blobs digest with
        | Some blob ->
          require_blob_size blob.size size_bytes;
          blob.size
        | None -> verify_loose_blob t ~digest ~size_bytes
      in
      verified := Map.set !verified ~key:digest ~data:size);
  if
    Map.fold !verified ~init:0 ~f:(fun ~key:_ ~data:size total -> total + size)
    > Admission.Limit.ceiling Referenced_resource_bytes
  then Json.fail Corrupt_store "referenced blob storage exceeds storage safety ceiling";
  t.committed_blobs <- !verified;
  validate_history_state state (Session_store.capture t.history |> Disk.unwrap);
  (* After daemon exit, a replacement may be visible before its parent
       was synced. Stabilize the validated Planning chain and HEAD before
       serving a durable receipt under this writer lock. Transaction and
       blob payloads installed by Workgraph were synced before rename. *)
  if sequence > 0
  then (
    Platform.sync_directory (path t "blobs");
    Platform.sync_directory (path t "transactions");
    Disk.sync_existing (path t "HEAD.json"));
  (* A descriptor replacement can be visible after interrupted parent sync,
       including in a workspace with no committed writes. *)
  Platform.sync_directory root_path;
  t, state
;;

let publish_upgrade file ~original descriptor =
  if not (String.equal (Disk.read file) original)
  then Json.fail Conflict "workspace descriptor changed during upgrade";
  let bytes = Storage.Descriptor.to_json descriptor |> Json.canonical in
  match Disk.protect (fun () -> Disk.replace file bytes) with
  | Ok () -> bytes
  | Error error ->
    Json.fail
      Outcome_unknown
      ("Workspace upgrade requires reopening to verify publication: " ^ error.message)
;;

let open_existing_with_index ~defer_search_index ~validate ~sw ~fs ~root =
  Disk.protect (fun () ->
    Disk.absolute root;
    let root_path = Eio.Path.(fs / root) in
    let lock = open_writer_lock ~sw root_path in
    let ownership_transferred = ref false in
    Exn.protect
      ~finally:(fun () -> if not !ownership_transferred then Eio.Resource.close lock)
      ~f:(fun () ->
        let file = Eio.Path.(root_path / "workspace.json") in
        let source, descriptor_bytes = read_existing_descriptor file in
        let t, state =
          replay_existing_locked
            ~defer_search_index
            ~fs
            ~root
            ~root_path
            ~lock
            ~source
            ~descriptor_bytes
        in
        validate t state;
        (match source with
         | Current _ -> ()
         | Released_v6 descriptor ->
           t.descriptor_bytes
           <- publish_upgrade file ~original:descriptor_bytes descriptor);
        ownership_transferred := true;
        t, state))
;;

let open_existing =
  open_existing_with_index ~defer_search_index:false ~validate:(fun _ _ -> ())
;;

let open_existing_for_daemon = open_existing_with_index ~defer_search_index:true

let read_capacity ~fs ~root =
  Disk.protect (fun () ->
    Disk.absolute root;
    Disk.require_directory Eio.Path.(fs / root);
    let source, _ = read_existing_descriptor Eio.Path.(fs / root / "workspace.json") in
    Storage.Descriptor.capacity (descriptor_of_existing source))
;;

let set_capacity ~sw ~fs ~root capacity =
  Disk.protect (fun () ->
    Disk.absolute root;
    let root_path = Eio.Path.(fs / root) in
    let lock = open_writer_lock ~sw root_path in
    Exn.protect
      ~finally:(fun () -> Eio.Resource.close lock)
      ~f:(fun () ->
        let file = Eio.Path.(root_path / "workspace.json") in
        let source, descriptor_bytes = read_existing_descriptor file in
        match source with
        | Released_v6 descriptor ->
          ignore
            (replay_existing_locked
               ~defer_search_index:true
               ~fs
               ~root
               ~root_path
               ~lock
               ~source
               ~descriptor_bytes
             : t * State.t);
          let descriptor = Storage.Descriptor.with_capacity descriptor capacity in
          ignore (publish_upgrade file ~original:descriptor_bytes descriptor : string)
        | Current descriptor ->
          let publication =
            Disk.protect (fun () ->
              if Admission.Profile.equal (Storage.Descriptor.capacity descriptor) capacity
              then (
                Disk.sync_existing file;
                Platform.sync_directory root_path)
              else
                Storage.Descriptor.with_capacity descriptor capacity
                |> Storage.Descriptor.to_json
                |> Json.canonical
                |> Disk.replace file)
          in
          (match publication with
           | Ok () -> ()
           | Error error ->
             Json.fail
               Outcome_unknown
               ("Capacity update requires readback or exact retry: " ^ error.message))))
;;

let commit_group_from_store t ~limits ~history_capture =
  { store_generation = t.cache_generation
  ; workspace_id = t.workspace
  ; capacity = t.capacity
  ; base_sequence = t.sequence
  ; base_retained_bytes = t.retained_bytes
  ; limits
  ; history_capture
  ; last_sequence = t.sequence
  ; last_digest = t.head
  ; candidate_receipts = t.receipts
  ; members_rev = []
  ; member_count = 0
  ; total_bytes = 0
  ; inline_bytes = 0
  }
;;

let begin_commit_group ?(limits = Planning_group_limits.default) t =
  Json.decode (fun () ->
    require_open t;
    commit_group_from_store
      t
      ~limits
      ~history_capture:(Session_store.cached_capture t.history))
;;

let group_receipt group ~key = Map.find group.candidate_receipts key

let commit_group_at_capacity group =
  group.member_count >= Planning_group_limits.max_members group.limits
  || group.total_bytes >= Planning_group_limits.max_transaction_bytes group.limits
  || group.total_bytes + group.inline_bytes
     >= Planning_group_limits.max_frame_bytes group.limits
;;

let require_prepared_workspace state ~workspace =
  if not (Id.Workspace.equal workspace (State.workspace state))
  then Json.fail Conflict "prepared transaction belongs to another workspace"
;;

let next_prepared_sequence prepared ~capacity ~previous =
  let state = State.candidate prepared in
  let sequence = previous + 1 in
  if State.revision state <> sequence then Json.fail Conflict "stale prepared transaction";
  if not (Admission.Profile.equal capacity (State.capacity state))
  then Json.fail Conflict "prepared transaction has a stale capacity profile";
  Admission.check
    ~replay:(State.is_ticket_retention prepared)
    capacity
    Planning_commits
    ~used:previous
    ~attempted:sequence
    ~kind:Invalid_argument
  |> Disk.unwrap;
  sequence
;;

let encode_member group ~prepared ~sequence ~key ~request_hash =
  let response =
    Json.obj
      [ "workspace_revision", Json.int sequence
      ; "durable", `True
      ; "result", State.result prepared
      ]
  in
  let tx =
    Json.obj
      [ "version", Current_format.value Planning_transaction
      ; "workspace_id", Id.Workspace.jsonaf_of_t group.workspace_id
      ; "sequence", Json.int sequence
      ; "previous", Option.value_map group.last_digest ~default:`Null ~f:Json.string
      ; "key", Json.string key
      ; "request_hash", Json.string request_hash
      ; "events", State.events prepared
      ; "response", response
      ]
  in
  ignore (Storage.Transaction.of_json tx |> Disk.unwrap : Storage.Transaction.t);
  if Map.mem group.candidate_receipts key
  then Json.fail Idempotency_conflict "receipt already committed";
  let bytes = Json.canonical tx in
  if String.length bytes > Planning_group_limits.maximum_single_transaction_bytes
  then Json.fail Invalid_argument "transaction exceeds 4 MiB";
  let used = group.base_retained_bytes + group.total_bytes in
  let attempted = used + String.length bytes in
  Admission.check
    ~replay:(State.is_ticket_retention prepared)
    group.capacity
    Planning_transaction_bytes
    ~used
    ~attempted
    ~kind:Invalid_argument
  |> Disk.unwrap;
  bytes, response
;;

let inline_bytes blobs =
  List.sum (module Int) blobs ~f:(fun (_, bytes) -> String.length bytes)
;;

let append_member group ~prepared ~sequence ~key ~request_hash ~bytes ~response =
  let digest = Json.hash bytes in
  let member =
    { name = filename sequence digest
    ; digest
    ; bytes
    ; blobs = State.blobs prepared
    ; required_blobs = State.required_blobs prepared
    }
  in
  { group with
    last_sequence = sequence
  ; last_digest = Some digest
  ; candidate_receipts =
      Map.set group.candidate_receipts ~key ~data:{ request_hash; response }
  ; members_rev = member :: group.members_rev
  ; member_count = group.member_count + 1
  ; total_bytes = group.total_bytes + String.length bytes
  ; inline_bytes = group.inline_bytes + inline_bytes member.blobs
  }
;;

let add_to_commit_group group ~prepared ~key ~request_hash =
  if State.is_ticket_retention prepared
  then
    Error
      (Transaction_rejected
         (Problem.create
            Invalid_argument
            "ticket retention requires verified archive publication"))
  else if commit_group_at_capacity group
  then Error Group_full
  else (
    let transaction =
      Json.decode (fun () ->
        let state = State.candidate prepared in
        require_prepared_workspace state ~workspace:group.workspace_id;
        let sequence =
          next_prepared_sequence
            prepared
            ~capacity:group.capacity
            ~previous:group.last_sequence
        in
        validate_domain_history state (Disk.unwrap group.history_capture);
        let bytes, response =
          encode_member group ~prepared ~sequence ~key ~request_hash
        in
        sequence, bytes, response)
    in
    match transaction with
    | Error problem -> Error (Transaction_rejected problem)
    | Ok (sequence, bytes, response) ->
      let total_bytes = group.total_bytes + String.length bytes in
      if
        total_bytes > Planning_group_limits.max_transaction_bytes group.limits
        || total_bytes + group.inline_bytes + inline_bytes (State.blobs prepared)
           > Planning_group_limits.max_frame_bytes group.limits
      then Error Group_full
      else (
        let group =
          append_member group ~prepared ~sequence ~key ~request_hash ~bytes ~response
        in
        Ok (group, response)))
;;

let require_planning_head t =
  if not (String.equal (Disk.read (path t "HEAD.json")) t.base_head_bytes)
  then (
    t.fenced <- true;
    Json.fail Conflict "workspace head changed externally");
  if not (String.equal (Disk.read (path t "workspace.json")) t.descriptor_bytes)
  then (
    t.fenced <- true;
    Json.fail Conflict "workspace identity changed externally")
;;

let require_journal t =
  Option.iter t.journal ~f:(fun journal ->
    match Planning_journal.check journal ~root:(path t "") with
    | Ok () -> ()
    | Error problem ->
      t.fenced <- true;
      raise (Json.Decode_error problem))
;;

let require_matching_history t group =
  let capture = Session_store.capture t.history |> Disk.unwrap in
  let expected = Disk.unwrap group.history_capture in
  if
    not
      (Option.equal
         String.equal
         (Session_store.Capture.head capture)
         (Session_store.Capture.head expected))
  then Json.fail Conflict "history changed after planning group preparation"
;;

let plan_group_blobs_under_lock t members =
  let directory = path t "blobs" in
  let native = ref String.Map.empty in
  let loose_copies = ref String.Map.empty in
  let adopted_loose = ref false in
  let verified = ref String.Map.empty in
  let ensure digest ~expected ~inline =
    check_digest digest;
    match Map.find !verified digest with
    | Some size -> require_blob_size size expected
    | None ->
      let size =
        match
          Map.find !(t.native_blobs) digest, Map.find t.committed_blobs digest, inline
        with
        | Some blob, _, _ ->
          let actual, size =
            File_content.Location.inspect
              blob.location
              ~root:(path t "")
              ~max_bytes:Resource.max_blob_bytes
            |> Disk.unwrap
          in
          if not (String.equal actual digest)
          then Json.fail Corrupt_store "blob digest mismatch";
          require_blob_size size (Some blob.size);
          size
        | None, Some size, _ -> verify_loose_blob t ~digest ~size_bytes:(Some size)
        | None, None, Some bytes ->
          native := Map.set !native ~key:digest ~data:bytes;
          String.length bytes
        | None, None, None ->
          let target = Eio.Path.(directory / digest) in
          (match Eio.Path.kind ~follow:false target with
           | `Regular_file ->
             let size = verify_loose_blob t ~digest ~size_bytes:expected in
             (* An adopted upload can have survived an interrupted install. *)
             Disk.sync_existing target;
             adopted_loose := true;
             size
           | `Not_found ->
             (match
                Session_store.inline_blob_for_planning t.history ~digest |> Disk.unwrap
              with
              | None -> Json.fail Corrupt_store "required planning blob is missing"
              | Some bytes ->
                (* Keep exceptional cross-journal adoption independent of the
                   frame's bounded inline admission. *)
                loose_copies := Map.set !loose_copies ~key:digest ~data:bytes;
                String.length bytes)
           | _ -> Json.fail Corrupt_store "invalid blob path")
      in
      require_blob_size size expected;
      verified := Map.set !verified ~key:digest ~data:size
  in
  List.iter members ~f:(fun member ->
    List.iter member.blobs ~f:(fun (digest, bytes) ->
      ensure digest ~expected:(Some (String.length bytes)) ~inline:(Some bytes));
    List.iter member.required_blobs ~f:(fun (digest, size) ->
      ensure digest ~expected:size ~inline:None));
  if not (Map.is_empty !loose_copies)
  then Disk.publish_entries directory ~files:(Map.to_alist !loose_copies)
  else if !adopted_loose
  then Platform.sync_directory directory;
  ( List.map (Map.to_alist !native) ~f:(fun (digest, bytes) ->
      { History_segment.kind = Blob; digest; bytes })
  , Map.fold !verified ~init:t.committed_blobs ~f:(fun ~key ~data committed ->
      Map.set committed ~key ~data) )
;;

let plan_group_blobs t members =
  if
    List.exists members ~f:(fun member ->
      not (List.is_empty member.blobs && List.is_empty member.required_blobs))
  then
    Session_store.with_blob_installation t.history ~f:(fun () ->
      Disk.protect (fun () -> plan_group_blobs_under_lock t members))
    |> Disk.unwrap
  else [], t.committed_blobs
;;

let install_commit_group ?on_buffer_admission t group members =
  if group.inline_bytes + group.total_bytes > Planning_group_limits.maximum_frame_bytes
  then Json.fail Invalid_argument "transaction exceeds planning journal frame size";
  let blobs, committed_blobs = plan_group_blobs t members in
  let batches =
    List.map members ~f:(fun member ->
      { History_segment.kind = Batch; digest = member.digest; bytes = member.bytes })
  in
  let head_bytes = Json.canonical (head_json group.last_sequence group.last_digest) in
  let transactions =
    List.fold members ~init:t.transactions ~f:(fun transactions member ->
      (member.name, member.bytes) :: transactions)
  in
  t.fenced <- true;
  let persist () =
    let root = path t "" in
    let journal =
      match t.journal with
      | Some journal -> journal
      | None ->
        Planning_journal.activate
          ~root
          ~workspace:t.workspace
          ~base_head:t.base_head_bytes
        |> Disk.unwrap
    in
    Planning_journal.append journal ~root (batches @ blobs) |> Disk.unwrap
  in
  let journal, locations =
    match
      Disk.protect (fun () ->
        match on_buffer_admission with
        | None -> persist ()
        | Some on_open ->
          Session_store.with_buffer_admission t.history ~on_open ~f:persist)
    with
    | Ok persisted -> persisted
    | Error error ->
      Json.fail Outcome_unknown ("recover workspace before retrying: " ^ error.message)
  in
  let native_blobs =
    List.fold
      locations
      ~init:!(t.native_blobs)
      ~f:(fun blobs (entry : History_segment.location) ->
        match entry.kind with
        | Batch -> blobs
        | Blob -> Map.set blobs ~key:entry.digest ~data:(native_blob entry))
  in
  t.head <- group.last_digest;
  t.head_bytes <- head_bytes;
  t.sequence <- group.last_sequence;
  t.transactions <- transactions;
  t.journal <- Some journal;
  t.native_blobs := native_blobs;
  t.committed_blobs <- committed_blobs;
  t.retained_bytes <- group.base_retained_bytes + group.total_bytes;
  t.receipts <- group.candidate_receipts;
  t.fenced <- false
;;

let commit_group ?on_buffer_admission t group =
  Disk.protect (fun () ->
    require_open t;
    if group.store_generation <> t.cache_generation || group.base_sequence <> t.sequence
    then Json.fail Conflict "stale prepared transaction group";
    match List.rev group.members_rev with
    | [] -> ()
    | _ :: _ as members ->
      require_storage_directories t;
      require_planning_head t;
      require_matching_history t group;
      install_commit_group ?on_buffer_admission t group members)
;;

let prepare_commit t ~prepared ~key ~request_hash ~history =
  let state = State.candidate prepared in
  require_prepared_workspace state ~workspace:t.workspace;
  let sequence =
    next_prepared_sequence prepared ~capacity:t.capacity ~previous:t.sequence
  in
  validate_domain_history state history;
  let group =
    commit_group_from_store
      t
      ~limits:Planning_group_limits.default
      ~history_capture:(Ok history)
  in
  let bytes, response = encode_member group ~prepared ~sequence ~key ~request_hash in
  append_member group ~prepared ~sequence ~key ~request_hash ~bytes ~response, response
;;

let commit ?on_buffer_admission t ~prepared ~key ~request_hash =
  Disk.protect (fun () ->
    require_storage_directories t;
    require_planning_head t;
    if State.is_ticket_retention prepared
    then
      Json.fail Invalid_argument "ticket retention requires verified archive publication";
    let history = Session_store.capture t.history |> Disk.unwrap in
    let group, response = prepare_commit t ~prepared ~key ~request_hash ~history in
    install_commit_group ?on_buffer_admission t group group.members_rev;
    response)
;;

let require_history_owner t =
  require_storage_directories t;
  require_planning_head t;
  require_journal t
;;

let with_history t ~f =
  Disk.protect (fun () ->
    require_history_owner t;
    f t.history |> Disk.unwrap)
;;

let with_buffered_history t ~f =
  Disk.protect (fun () ->
    require_open t;
    f t.history ~validate:(fun () -> require_history_owner t) |> Disk.unwrap)
;;

let flush_buffered_history t ?on_before_publish () =
  Session_store.flush_buffered
    t.history
    ~validate:(fun () -> require_history_owner t)
    ?on_before_publish
    ()
;;

let start_buffered_history_flush t =
  Session_store.start_buffered_flush
    t.history
    ~validate:(fun () -> require_history_owner t)
    ()
;;

let finish_buffered_history_flush t flush result =
  let result = Session_store.finish_buffered_flush t.history flush result in
  result, Session_store.buffered_bytes t.history
;;

let history_capture t = with_history t ~f:Session_store.capture

let prepare_history_archive t ~destination ~sessions ~max_bytes =
  with_history t ~f:(fun history ->
    Session_store.Cold.prepare history ~destination ~sessions ~max_bytes)
;;

let publish_history_archive t plan staged ~validate =
  with_history t ~f:(fun history ->
    Session_store.Cold.publish history plan staged ~validate)
;;

let reclaim_history_archive t = with_history t ~f:Session_store.Cold.reclaim

let require_retention_state t state =
  require_history_owner t;
  require_prepared_workspace state ~workspace:t.workspace;
  if
    State.revision state <> t.sequence
    || not (Admission.Profile.equal t.capacity (State.capacity state))
  then Json.fail Conflict "ticket retention requires the current published capture"
;;

let protect_ticket_sessions state history candidates =
  let runs = State.agent_runs state in
  let active session =
    (not (Session.archived session))
    || Option.exists (Session.run session) ~f:(fun id ->
      match Agent_run.get_run runs id with
      | Some run -> not (Agent_run.Status.terminal run.status)
      | None -> true)
  in
  let active_sessions, scoped_tickets =
    List.fold
      (Session_store.Capture.sessions history)
      ~init:(Session_id.Set.empty, Id.Ticket.Set.empty)
      ~f:(fun (sessions, tickets) session ->
        if not (active session)
        then sessions, tickets
        else (
          let tickets =
            List.fold (Session.scopes session) ~init:tickets ~f:(fun tickets -> function
              | Entity_ref.Ticket id -> Set.add tickets id
              | Workspace | Project _ | Milestone _ | Resource _ -> tickets)
          in
          Set.add sessions (Session.id session), tickets))
  in
  List.map candidates ~f:(fun (candidate : Ticket_retention.Candidate.t) ->
    let active_attempt_sessions =
      Agent_run.attempts_for_ticket runs candidate.ticket
      |> List.exists ~f:(fun attempt ->
        let active ids = List.exists ids ~f:(Set.mem active_sessions) in
        active attempt.Attempt.sessions
        || Option.exists (Agent_run.get_run runs attempt.run) ~f:(fun run ->
          active run.sessions))
    in
    if Set.mem scoped_tickets candidate.ticket || active_attempt_sessions
    then Ticket_retention.Candidate.with_active_session candidate
    else candidate)
;;

let ticket_retention_candidates t ~state ~cutoff_unix_ms =
  Disk.protect (fun () ->
    require_retention_state t state;
    if Int64.(cutoff_unix_ms < 0L)
    then Json.fail Invalid_argument "ticket retention cutoff must be nonnegative";
    let history = Session_store.capture t.history |> Disk.unwrap in
    State.ticket_retention_candidates state ~cutoff_unix_ms
    |> protect_ticket_sessions state history)
;;

let ticket_archive_directory t ~destination ~create =
  Disk.absolute destination;
  let require_available directory =
    match Eio.Path.kind ~follow:false directory with
    | `Directory -> ()
    | `Not_found ->
      Json.fail Storage_unavailable "ticket archive destination is unavailable"
    | _ ->
      Json.fail Invalid_argument "ticket archive destination must be a real directory"
  in
  let destination_path = Eio.Path.(t.fs / destination) in
  require_available destination_path;
  let root = Platform.realpath t.root in
  let resolved = Platform.realpath destination in
  if String.equal root resolved || String.is_prefix resolved ~prefix:(root ^ "/")
  then
    Json.fail Invalid_argument "ticket archive destination must be outside the workspace";
  let workspace = Eio.Path.(destination_path / Id.Workspace.to_string t.workspace) in
  let directory = Eio.Path.(workspace / "tickets") in
  let ensure = if create then Disk.ensure_directory else require_available in
  ensure workspace;
  ensure directory;
  directory
;;

let ticket_archive_filename (entry : Ticket_retention.Entry.t) = entry.digest ^ ".json"

let verified_ticket_archive_bytes path (entry : Ticket_retention.Entry.t) =
  (match Eio.Path.kind ~follow:false path with
   | `Not_found ->
     Json.fail Storage_unavailable "published ticket archive file is unavailable"
   | _ -> ());
  let bytes = Disk.read_with_limit path ~max_bytes:Ticket_retention.max_archive_bytes in
  if not (String.equal (Json.hash bytes) entry.digest)
  then Json.fail Corrupt_store "ticket archive content digest mismatch";
  bytes
;;

let install_ticket_archive directory (entry, bytes) =
  let basename = ticket_archive_filename entry in
  let target = Eio.Path.(directory / basename) in
  (match Eio.Path.kind ~follow:false target with
   | `Not_found ->
     let staged =
       Disk.stage_file directory ~basename ~write:(fun path -> Disk.write_new path bytes)
     in
     (try Platform.link_exclusive ~src:staged ~dst:target with
      | Json.Decode_error problem when Problem.equal_kind problem.kind Conflict -> ());
     Eio.Path.unlink staged
   | _ -> ());
  ignore (verified_ticket_archive_bytes target entry : string);
  Disk.sync_existing target
;;

let archive_tickets t ~state ~destination ~candidates ~cutoff_unix_ms ~actor ~timestamp =
  Disk.protect (fun () ->
    require_retention_state t state;
    let history = Session_store.capture t.history |> Disk.unwrap in
    let candidates = protect_ticket_sessions state history candidates in
    let prepared, archives, report =
      State.prepare_ticket_retention
        state
        ~candidates
        ~cutoff_unix_ms
        ~actor
        ~timestamp
        ()
      |> Disk.unwrap
    in
    let request_hash = Json.hash (Json.canonical (State.events prepared)) in
    let key = Id.Actor.to_string actor ^ ":retention-" ^ request_hash in
    let group, _ = prepare_commit t ~prepared ~key ~request_hash ~history in
    let directory = ticket_archive_directory t ~destination ~create:true in
    List.iter archives ~f:(install_ticket_archive directory);
    Platform.sync_directory directory;
    commit_group t group |> Disk.unwrap;
    State.candidate prepared, report)
;;

let read_ticket_archive t ~state ~destination ~ticket =
  Disk.protect (fun () ->
    require_retention_state t state;
    let entry =
      match State.ticket_archive state ticket with
      | Some entry -> entry
      | None -> Json.fail Not_found "ticket does not have a retained archive entry"
    in
    let directory = ticket_archive_directory t ~destination ~create:false in
    let path = Eio.Path.(directory / ticket_archive_filename entry) in
    let bytes = verified_ticket_archive_bytes path entry in
    let json = Json.parse bytes |> Disk.unwrap in
    Json.fields json ~allowed:[ "version"; "workspace_id"; "ticket" ];
    let archived = Json.field json "ticket" in
    if
      (not (String.equal (Json.text (Json.field json "version")) "1"))
      || (not
            (Id.Workspace.equal
               (Id.Workspace.t_of_jsonaf (Json.field json "workspace_id"))
               t.workspace))
      || (not (Id.Ticket.equal (Id.Ticket.t_of_jsonaf (Json.field archived "id")) ticket))
      || Json.integer (Json.field archived "revision") <> entry.revision
    then
      Json.fail Corrupt_store "ticket archive identity does not match its catalog entry";
    json)
;;

let with_planning_blobs t snapshot =
  Snapshot.with_planning_blobs
    snapshot
    (Map.map !(t.native_blobs) ~f:(fun blob -> blob.location))
;;

let capture t ~state =
  Disk.protect (fun () ->
    if t.closed || t.fenced
    then Json.fail Workspace_closed "workspace unavailable for capture";
    require_storage_directories t;
    if State.revision state <> t.sequence
    then Json.fail Conflict "capture state differs from durable head";
    require_planning_head t;
    require_journal t;
    Snapshot.create
      ~state
      ~source_root:t.root
      ~descriptor:t.descriptor_bytes
      ~head_bytes:t.head_bytes
      ~transactions:t.transactions
    |> Disk.unwrap
    |> with_planning_blobs t
    |> fun snapshot ->
    Snapshot.with_history snapshot (history_capture t |> Disk.unwrap) |> Disk.unwrap)
;;

let capture_at t ~revision =
  Disk.protect (fun () ->
    if t.closed || t.fenced
    then Json.fail Workspace_closed "workspace unavailable for capture";
    require_storage_directories t;
    if revision < 0 || revision > t.sequence
    then Json.fail Conflict "captured revision is no longer in this workspace";
    require_planning_head t;
    require_journal t;
    let descriptor = Json.parse t.descriptor_bytes |> Disk.unwrap in
    let workspace = Id.Workspace.t_of_jsonaf (Json.field descriptor "workspace_id") in
    let initial =
      State.empty_with_capacity
        ~capacity:t.capacity
        ~workspace
        ~name:(Json.text (Json.field descriptor "name"))
      |> Disk.unwrap
    in
    let chronological = List.take (List.rev t.transactions) revision in
    let state =
      List.fold chronological ~init:initial ~f:(fun state (_, bytes) ->
        let tx = Json.parse bytes |> Disk.unwrap in
        State.replay state (Json.field tx "events") |> Disk.unwrap)
    in
    let digest =
      Option.map (List.last chronological) ~f:(fun (_, bytes) -> Json.hash bytes)
    in
    Snapshot.create
      ~state
      ~source_root:t.root
      ~descriptor:t.descriptor_bytes
      ~head_bytes:(Json.canonical (head_json revision digest))
      ~transactions:(List.rev chronological)
    |> Disk.unwrap
    |> with_planning_blobs t)
;;

let capture_at_history t ~revision ~history_head =
  Result.bind (capture_at t ~revision) ~f:(fun snapshot ->
    Result.bind
      (with_history t ~f:(fun history ->
         Session_store.capture_at history ~head:history_head))
      ~f:(Snapshot.with_history snapshot))
;;

let export t ~state ~destination =
  Result.bind (capture t ~state) ~f:(fun snapshot ->
    Snapshot.write
      snapshot
      ~fs:t.fs
      ~destination
      ~stage:(destination ^ ".exporting")
      ~check_cancelled:ignore
      ~before_publish:ignore)
;;

let heartbeat_cache t =
  match t.heartbeats with
  | Some cache -> Ok cache
  | None ->
    Result.map (Heartbeat.open_existing ~fs:t.fs ~root:t.root) ~f:(fun cache ->
      t.heartbeats <- Some cache;
      cache)
;;

let heartbeat t ~run ~actor ~now_unix_ms =
  with_history t ~f:(fun _ ->
    Result.bind (heartbeat_cache t) ~f:(fun cache ->
      Heartbeat.observe cache ~run ~actor ~now_unix_ms))
;;

let heartbeat_get t ~run =
  with_history t ~f:(fun _ ->
    Result.bind (heartbeat_cache t) ~f:(fun cache -> Heartbeat.get cache ~run))
;;

let flush_heartbeats t =
  with_history t ~f:(fun _ ->
    match t.heartbeats with
    | None -> Ok ()
    | Some cache -> Heartbeat.flush cache)
;;

let heartbeat_observations t =
  with_history t ~f:(fun _ -> Result.map (heartbeat_cache t) ~f:Heartbeat.observations)
;;

let cached_admission t =
  Json.decode (fun () ->
    if t.closed then Json.fail Workspace_closed "workspace is closed";
    if t.fenced then Json.fail Outcome_unknown "workspace requires close and recovery";
    [ Admission.create ~profile:t.capacity Planning_commits ~used:t.sequence
      |> Disk.unwrap
    ; Admission.create
        ~profile:t.capacity
        Planning_transaction_bytes
        ~used:t.retained_bytes
      |> Disk.unwrap
    ]
    @ (Session_store.cached_admission t.history |> Disk.unwrap)
    @ Upload.admission t.uploads)
;;

let admission t =
  Disk.protect (fun () ->
    require_storage_directories t;
    ignore (Session_store.admission t.history |> Disk.unwrap : Admission.t list);
    cached_admission t |> Disk.unwrap)
;;
