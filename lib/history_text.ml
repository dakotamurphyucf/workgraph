open Core

let consume decoder bytes =
  Uutf.Manual.src decoder bytes 0 (Bytes.length bytes);
  let rec decode () =
    match Uutf.decode decoder with
    | `End | `Await -> ()
    | `Malformed _ -> Json.fail Invalid_argument "searchable text must be complete UTF-8"
    | `Uchar _ -> decode ()
  in
  decode ()
;;

let validate path =
  Disk.protect (fun () ->
    (match Eio.Path.kind ~follow:false path with
     | `Regular_file -> ()
     | _ -> Json.fail Corrupt_store "searchable text requires regular blob");
    Eio.Path.with_open_in path (fun file ->
      let size = Eio.File.size file in
      let capacity =
        if Optint.Int63.compare size (Optint.Int63.of_int (256 * 1024)) < 0
        then Int.max 1 (Optint.Int63.to_int size)
        else 256 * 1024
      in
      let buffer = Cstruct.create capacity in
      let decoder = Uutf.decoder ~encoding:`UTF_8 `Manual in
      let rec loop () =
        match Eio.Flow.single_read file buffer with
        | count ->
          consume decoder (Cstruct.to_bytes ~len:count buffer);
          loop ()
        | exception End_of_file -> consume decoder (Bytes.create 0)
      in
      loop ()))
;;

let inspect_location location ~root =
  Disk.protect (fun () ->
    let decoder = Uutf.decoder ~encoding:`UTF_8 `Manual in
    let digest_size =
      File_content.Location.inspect_chunks
        location
        ~root
        ~max_bytes:Resource.max_blob_bytes
        ~f:(fun _ chunk -> consume decoder (Cstruct.to_bytes chunk))
      |> Disk.unwrap
    in
    consume decoder (Bytes.create 0);
    digest_size)
;;
