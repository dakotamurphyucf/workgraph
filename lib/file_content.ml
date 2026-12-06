open Core

let buffer_bytes = 256 * 1024
let max_file_bytes = 1024 * 1024 * 1024

type selection =
  | Whole
  | Extent of
      { offset : int
      ; length : int
      }

let check path =
  match Eio.Path.kind ~follow:false path with
  | `Regular_file -> ()
  | _ -> Json.fail Corrupt_store "blob must be a regular file"
;;

let size file ~max_bytes =
  if max_bytes <= 0 || max_bytes > max_file_bytes
  then Json.fail Invalid_argument "invalid streaming file bound";
  let n = Eio.File.size file in
  if Optint.Int63.compare n (Optint.Int63.of_int max_bytes) > 0
  then Json.fail Corrupt_store "file exceeds streaming byte limit";
  Optint.Int63.to_int n
;;

let with_file path ~max_bytes f =
  check path;
  Eio.Path.with_open_in path (fun file -> f file (size file ~max_bytes))
;;

let pread_exact file ~offset chunk =
  try Eio.File.pread_exact file ~file_offset:(Optint.Int63.of_int offset) [ chunk ] with
  | End_of_file -> Json.fail Corrupt_store "blob changed or was truncated during read"
;;

let with_source path selection ~max_bytes f =
  match selection with
  | Whole ->
    with_file path ~max_bytes (fun file length ->
      let result = f file ~offset:0 ~length in
      if length <> size file ~max_bytes
      then Json.fail Corrupt_store "blob changed during read";
      result)
  | Extent { offset; length } ->
    if max_bytes <= 0 || max_bytes > max_file_bytes
    then Json.fail Invalid_argument "invalid streaming file bound";
    if length > max_bytes then Json.fail Corrupt_store "file exceeds streaming byte limit";
    check path;
    Eio.Path.with_open_in path (fun file ->
      let end_offset = Optint.Int63.of_int (offset + length) in
      let check_extent () =
        if Optint.Int63.compare (Eio.File.size file) end_offset < 0
        then Json.fail Corrupt_store "captured file extent is truncated"
      in
      check_extent ();
      let result = f file ~offset ~length in
      check_extent ();
      result)
;;

let scan file ~offset:base total ~write =
  let buffer = Cstruct.create (Int.min buffer_bytes total) in
  let rec loop offset ctx =
    if offset = total
    then Digestif.SHA256.(get ctx |> to_hex)
    else (
      let length = Int.min buffer_bytes (total - offset) in
      let chunk = Cstruct.sub buffer 0 length in
      pread_exact file ~offset:(base + offset) chunk;
      let ctx = Digestif.SHA256.feed_bigstring ctx ~len:length buffer.buffer in
      write offset chunk;
      loop (offset + length) ctx)
  in
  loop 0 Digestif.SHA256.empty
;;

let inspect_selected_chunks path selection ~max_bytes ~f =
  Disk.protect (fun () ->
    with_source path selection ~max_bytes (fun file ~offset ~length ->
      scan file ~offset length ~write:f, length))
;;

let inspect path ~max_bytes =
  inspect_selected_chunks path Whole ~max_bytes ~f:(fun _ _ -> ())
;;

let read_range path ~max_bytes ~offset ~length =
  Disk.protect (fun () ->
    if offset < 0 || length < 0 || length > buffer_bytes
    then Json.fail Invalid_argument "range length must be 0..262144 bytes";
    with_file path ~max_bytes (fun file total ->
      if offset > total then Json.fail Invalid_argument "offset is beyond blob end";
      let length = Int.min length (total - offset) in
      let buffer = Cstruct.create length in
      pread_exact file ~offset buffer;
      Cstruct.to_string buffer, total))
;;

let inspect_open_range file ~base ~total ~expected_size ~offset ~length =
  if total <> expected_size then Json.fail Corrupt_store "verified blob size mismatch";
  if offset > total then Json.fail Invalid_argument "offset is beyond blob end";
  let length = Int.min length (total - offset) in
  let bytes = Bytes.create length in
  let digest =
    scan file ~offset:base total ~write:(fun start chunk ->
      let first = Int.max start offset in
      let stop = Int.min (start + Cstruct.length chunk) (offset + length) in
      if first < stop
      then
        Cstruct.blit_to_bytes chunk (first - start) bytes (first - offset) (stop - first))
  in
  digest, total, Bytes.to_string bytes
;;

let inspect_range path ~max_bytes ~expected_size ~offset ~length =
  Disk.protect (fun () ->
    if offset < 0 || length < 0 || length > buffer_bytes
    then Json.fail Invalid_argument "invalid verified read range";
    with_source path Whole ~max_bytes (fun file ~offset:base ~length:total ->
      inspect_open_range file ~base ~total ~expected_size ~offset ~length))
;;

let copy_open_file file ~offset ~length ~dst =
  let digest =
    Eio.Path.with_open_out ~create:(`Exclusive 0o600) dst (fun output ->
      let digest =
        scan file ~offset length ~write:(fun _ bytes -> Eio.Flow.write output [ bytes ])
      in
      Eio.File.sync output;
      digest)
  in
  digest, length
;;

let copy src ~dst ~max_bytes =
  Disk.protect (fun () ->
    let digest, total =
      with_source src Whole ~max_bytes (fun file ~offset ~length ->
        copy_open_file file ~offset ~length ~dst)
    in
    Platform.sync_directory (Disk.parent dst);
    digest, total)
;;

module Location = struct
  type source =
    { directory : string option
    ; relative : string
    ; selection : selection
    }

  type t =
    | Source of source
    | Redirected of source * (unit -> t option)

  let create ~relative ~selection =
    if
      String.mem relative '\000'
      || String.mem relative '\\'
      || List.exists (String.split relative ~on:'/') ~f:(function
        | "" | "." | ".." -> true
        | _ -> false)
    then Error (Problem.create Invalid_argument "expected a safe relative file path")
    else Ok (Source { directory = None; relative; selection })
  ;;

  let loose ~relative = create ~relative ~selection:Whole

  let extent ~relative ~offset ~length =
    if
      offset < 0
      || length < 0
      || length > max_file_bytes
      || offset > Int.max_value - length
    then Error (Problem.create Invalid_argument "invalid captured file extent")
    else create ~relative ~selection:(Extent { offset; length })
  ;;

  let relative = function
    | Source { directory = None; relative; selection = _ } -> Some relative
    | Source _ | Redirected _ -> None
  ;;

  let archive ~directory ~relative =
    Json.decode (fun () ->
      Disk.absolute directory;
      match loose ~relative |> Disk.unwrap with
      | Source source -> Source { source with directory = Some directory }
      | Redirected _ -> assert false)
  ;;

  let redirected t ~lookup =
    match t with
    | Source source | Redirected (source, _) -> Redirected (source, lookup)
  ;;

  let source_path source root =
    match source.directory with
    | None -> Eio.Path.(root / source.relative)
    | Some directory ->
      let dir = Eio.Path.(root / directory) in
      let require_available path =
        match Eio.Path.kind ~follow:false path with
        | `Directory -> ()
        | `Not_found -> Json.fail Storage_unavailable "history archive is unavailable"
        | _ -> Json.fail Corrupt_store "history archive directory is unsafe"
      in
      require_available dir;
      let rec below parent = function
        | [ name ] -> Eio.Path.(parent / name)
        | name :: tail ->
          let path = Eio.Path.(parent / name) in
          require_available path;
          below path tail
        | [] -> assert false
      in
      let path = below dir (String.split source.relative ~on:'/') in
      (match Eio.Path.kind ~follow:false path with
       | `Not_found ->
         Json.fail Storage_unavailable "history archive object is unavailable"
       | _ -> ());
      path
  ;;

  let source = function
    | Source source | Redirected (source, _) -> source
  ;;

  let read t ~root ~max_bytes f =
    let run source entered =
      Disk.protect (fun () ->
        let path = source_path source root in
        with_source path source.selection ~max_bytes (fun file ~offset ~length ->
          entered := true;
          f file ~offset ~length))
    in
    let entered = ref false in
    match t with
    | Source source -> run source entered
    | Redirected (fallback, lookup) ->
      let current = lookup () |> Option.value_map ~default:fallback ~f:source in
      (match run current entered with
       | Error _ as error when not !entered ->
         (match lookup () with
          | Some replacement when not (phys_equal current (source replacement)) ->
            run (source replacement) entered
          | None | Some _ -> error)
       | result -> result)
  ;;

  let inspect_chunks t ~root ~max_bytes ~f =
    read t ~root ~max_bytes (fun file ~offset ~length ->
      scan file ~offset length ~write:f, length)
  ;;

  let inspect t ~root ~max_bytes = inspect_chunks t ~root ~max_bytes ~f:(fun _ _ -> ())

  let inspect_range t ~root ~max_bytes ~expected_size ~offset ~length =
    if offset < 0 || length < 0 || length > buffer_bytes
    then Error (Problem.create Invalid_argument "invalid verified read range")
    else
      read t ~root ~max_bytes (fun file ~offset:base ~length:total ->
        inspect_open_range file ~base ~total ~expected_size ~offset ~length)
  ;;

  let stage_copy t ~root ~dst ~max_bytes =
    read t ~root ~max_bytes (fun file ~offset ~length ->
      copy_open_file file ~offset ~length ~dst)
  ;;

  let copy t ~root ~dst ~max_bytes =
    let open Result.Let_syntax in
    let%bind identity = stage_copy t ~root ~dst ~max_bytes in
    Disk.protect (fun () ->
      Platform.sync_directory (Disk.parent dst);
      identity)
  ;;
end
