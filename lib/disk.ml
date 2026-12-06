open Core

let protect f =
  try Json.decode f with
  | Eio.Io _ as exn -> Error (Problem.create Storage_unavailable (Exn.to_string exn))
  | Core_unix.Unix_error _ as exn ->
    Error (Problem.create Storage_unavailable (Exn.to_string exn))
;;

let unwrap = function
  | Ok value -> value
  | Error error -> raise (Json.Decode_error error)
;;

let absolute path =
  if String.mem path '\000' then Json.fail Invalid_argument "path contains a NUL byte";
  if not (Filename.is_absolute path)
  then Json.fail Invalid_argument "path must be absolute"
;;

let parent path =
  match Eio.Path.split path with
  | Some (parent, _) -> parent
  | None -> Json.fail Invalid_argument "path has no parent"
;;

let ensure_directory path =
  match Eio.Path.kind ~follow:false path with
  | `Directory -> ()
  | `Not_found ->
    (try Eio.Path.mkdir ~perm:0o700 path with
     | Eio.Io (Eio.Fs.E (Already_exists _), _) ->
       (* Concurrent explicit setup may have created this exact directory after
          our observation. Accept only a real directory, and sync its parent
          ourselves before acknowledging successful setup. *)
       (match Eio.Path.kind ~follow:false path with
        | `Directory -> ()
        | _ -> Json.fail Invalid_argument "expected real directory, not symlink"));
    Platform.sync_directory (parent path)
  | _ -> Json.fail Invalid_argument "expected real directory, not symlink"
;;

let require_directory path =
  match Eio.Path.kind ~follow:false path with
  | `Directory -> ()
  | _ -> Json.fail Corrupt_store "expected real canonical directory"
;;

let read_with_limit path ~max_bytes =
  if max_bytes <= 0 || max_bytes > 64 * 1024 * 1024
  then Json.fail Invalid_argument "invalid file size bound";
  (match Eio.Path.kind ~follow:false path with
   | `Regular_file -> ()
   | _ -> Json.fail Corrupt_store "expected regular file");
  Eio.Path.with_open_in path (fun file ->
    if Optint.Int63.compare (Eio.File.size file) (Optint.Int63.of_int max_bytes) > 0
    then Json.fail Corrupt_store "file exceeds byte limit";
    try Eio.Buf_read.(of_flow file ~max_size:(max_bytes + 1) |> take_all) with
    | Eio.Buf_read.Buffer_limit_exceeded ->
      Json.fail Corrupt_store "file grew beyond byte limit")
;;

let read path = read_with_limit path ~max_bytes:(4 * 1024 * 1024)

let write_new_file path content =
  Eio.Path.with_open_out ~create:(`Exclusive 0o600) path (fun file ->
    Eio.Flow.copy_string content file;
    Eio.File.sync file)
;;

let write_new path content =
  write_new_file path content;
  Platform.sync_directory (parent path)
;;

let sync_existing path =
  (match Eio.Path.kind ~follow:false path with
   | `Regular_file -> ()
   | _ -> Json.fail Corrupt_store "expected regular file to synchronize");
  Platform.sync_file path
;;

let sequence = Atomic.make 0

let replacement_path directory basename =
  (* An interrupted temporary file is never reused or taken as authoritative. *)
  let rec choose () =
    let temporary =
      Eio.Path.(
        directory / (basename ^ ".tmp-" ^ Int.to_string (Atomic.fetch_and_add sequence 1)))
    in
    match Eio.Path.kind ~follow:false temporary with
    | `Not_found -> temporary
    | _ -> choose ()
  in
  choose ()
;;

let check_basename basename =
  if
    String.is_empty basename
    || String.equal basename "."
    || String.equal basename ".."
    || String.mem basename '\000'
    || String.mem basename '/'
    || String.mem basename '\\'
  then Json.fail Invalid_argument "expected a replacement basename"
;;

let stage_file directory ~basename ~write =
  check_basename basename;
  let temporary = replacement_path directory basename in
  write temporary;
  temporary
;;

let replace_validated_entries ~sync_staging directory ~files =
  let staged =
    List.map files ~f:(fun (basename, content) ->
      let temporary = replacement_path directory basename in
      write_new_file temporary content;
      temporary, Eio.Path.(directory / basename))
  in
  if sync_staging && not (List.is_empty staged) then Platform.sync_directory directory;
  List.iter staged ~f:(fun (temporary, target) -> Eio.Path.rename temporary target);
  Platform.sync_directory directory
;;

let checked_replace_entries ~sync_staging directory ~files =
  let basenames = List.map files ~f:fst in
  List.iter basenames ~f:check_basename;
  if List.contains_dup basenames ~compare:String.compare
  then Json.fail Invalid_argument "duplicate replacement basename";
  replace_validated_entries ~sync_staging directory ~files
;;

let replace_entries directory ~files =
  checked_replace_entries ~sync_staging:true directory ~files
;;

let publish_entries directory ~files =
  checked_replace_entries ~sync_staging:false directory ~files
;;

let replace path content =
  match Eio.Path.split path with
  | Some (directory, basename) ->
    replace_validated_entries ~sync_staging:true directory ~files:[ basename, content ]
  | None -> Json.fail Invalid_argument "invalid path"
;;
