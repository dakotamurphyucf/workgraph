open Core

module Stamp = struct
  type t = Eio.File.Stat.t

  let read path =
    match Eio.Path.stat ~follow:false path with
    | { kind = `Regular_file; _ } as stat -> stat
    | _ | (exception Eio.Io (Eio.Fs.E (Not_found _), _)) ->
      Json.fail Corrupt_store "blob must be a regular file"
  ;;

  let equal (a : t) (b : t) =
    Int64.equal a.dev b.dev
    && Int64.equal a.ino b.ino
    && Optint.Int63.equal a.size b.size
    && Float.equal a.mtime b.mtime
    && Float.equal a.ctime b.ctime
  ;;
end

module Prefix = struct
  type t =
    { indexed_outcome : Search.Text.Indexed_outcome.t
    ; bytes_read : int
    ; total_bytes : int
    }

  let create ~bytes ~total_bytes =
    let bytes_read = String.length bytes in
    let prefix_bytes, valid =
      Uutf.String.fold_utf_8
        (fun (prefix_bytes, valid) offset -> function
           | `Uchar _ -> prefix_bytes, valid
           | `Malformed invalid ->
             if offset + String.length invalid = bytes_read && total_bytes > bytes_read
             then Int.min prefix_bytes offset, valid
             else prefix_bytes, false)
        (bytes_read, true)
        bytes
    in
    let outcome =
      if valid
      then Search.Text.Content { text = String.prefix bytes prefix_bytes; total_bytes }
      else Invalid_utf8
    in
    let indexed_outcome = Search.Text.Indexed_outcome.create outcome in
    { indexed_outcome; bytes_read; total_bytes }
  ;;

  let indexed_outcome t = t.indexed_outcome
  let bytes_read t = t.bytes_read
  let total_bytes t = t.total_bytes
end

type source =
  | Loose
  | Packed
[@@deriving compare, hash, sexp_of]

module Key = struct
  type t =
    { source : source
    ; digest : string
    ; max_bytes : int
    }
  [@@deriving compare, hash, sexp_of]
end

module Entries = Hash_queue.Make (Key)

type entry =
  { stamp : Stamp.t
  ; prefix : Prefix.t
  }

type t =
  { entries : entry Entries.t
  ; mutable bytes : int
  }

let create () = { entries = Entries.create (); bytes = 0 }

let clear t =
  Entries.clear t.entries;
  t.bytes <- 0
;;

type lookup =
  | Miss
  | Current of Prefix.t
  | Changed of Prefix.t

let find t ~source ~digest ~max_bytes ~stamp =
  let key = { Key.source; digest; max_bytes } in
  match Entries.lookup_and_move_to_back t.entries key with
  | None -> Miss
  | Some entry ->
    if Stamp.equal entry.stamp stamp then Current entry.prefix else Changed entry.prefix
;;

let add t ~source ~digest ~max_bytes ~stamp prefix =
  let key = { Key.source; digest; max_bytes } in
  Option.iter (Entries.lookup_and_remove t.entries key) ~f:(fun entry ->
    t.bytes <- t.bytes - Prefix.bytes_read entry.prefix);
  Entries.enqueue_back_exn t.entries key { stamp; prefix };
  t.bytes <- t.bytes + Prefix.bytes_read prefix;
  while Entries.length t.entries > 128 || t.bytes > 2 * 1024 * 1024 do
    let entry = Entries.dequeue_front_exn t.entries in
    t.bytes <- t.bytes - Prefix.bytes_read entry.prefix
  done
;;
