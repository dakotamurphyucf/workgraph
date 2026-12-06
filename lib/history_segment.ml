open Core
module Sha256 = Digestif.SHA256

type kind =
  | Batch
  | Blob
[@@deriving equal]

type entry =
  { kind : kind
  ; digest : string
  ; bytes : string
  }

type location =
  { kind : kind
  ; digest : string
  ; offset : int
  ; length : int
  }
[@@deriving equal]

type identity =
  { device : int64
  ; inode : int64
  }
[@@deriving equal]

type profile =
  | History
  | Planning

type bounds =
  { group_bytes : int
  ; entries : int
  ; batch_bytes : int
  }

let maximum_group_bytes = 32 * 1024 * 1024
let maximum_entries = 128 * ((128 * 2) + 1)

let history_bounds =
  { group_bytes = maximum_group_bytes
  ; entries = maximum_entries
  ; batch_bytes = 4 * 1024 * 1024
  }
;;

let planning_bounds =
  { group_bytes = Planning_group_limits.maximum_frame_bytes
  ; entries =
      Planning_group_limits.maximum_members * (1 + Transaction_limit.max_operations)
  ; batch_bytes = Planning_group_limits.maximum_single_transaction_bytes
  }
;;

let bounds = function
  | History -> history_bounds
  | Planning -> planning_bounds
;;

let maximum_segment_bytes = Int.max_value
let frame_magic = "WGSEG001"
let footer = "WGEND001"
let checksum_bytes = 32
let header_bytes = 16 + checksum_bytes
let count_bytes = 4
let entry_header_bytes = 1 + checksum_bytes + 4
let minimum_body_bytes = count_bytes + entry_header_bytes + 1

let body_limit bounds =
  count_bytes + (bounds.entries * entry_header_bytes) + bounds.group_bytes
;;

let frame_limit bounds = header_bytes + body_limit bounds + String.length footer
let maximum_frame_bytes = frame_limit history_bounds
let create path = Disk.protect (fun () -> Disk.write_new path "")

let regular_stat (stat : Eio.File.Stat.t) =
  match stat.kind with
  | `Regular_file -> { device = stat.dev; inode = stat.ino }
  | _ -> Json.fail Corrupt_store "history segment must be a regular file"
;;

let path_identity path = Eio.Path.stat ~follow:false path |> regular_stat
let identify path = Disk.protect (fun () -> path_identity path)

let require_identity expected actual =
  if not (equal_identity expected actual)
  then Json.fail Conflict "history segment file identity changed"
;;

let checked_file ?identity path open_file f =
  let before = path_identity path in
  Option.iter identity ~f:(fun expected -> require_identity expected before);
  open_file path (fun file ->
    let opened = Eio.File.stat file |> regular_stat in
    require_identity before opened;
    let result = f file in
    require_identity opened (path_identity path);
    result)
;;

let file_size file = Eio.File.size file |> Optint.Int63.to_int

let check_end ?identity path ~expected_end =
  Disk.protect (fun () ->
    if expected_end < 0
    then Json.fail Invalid_argument "invalid expected history segment offset";
    let stat = Eio.Path.stat ~follow:false path in
    let actual = regular_stat stat in
    Option.iter identity ~f:(fun expected -> require_identity expected actual);
    if Optint.Int63.compare stat.size (Optint.Int63.of_int expected_end) <> 0
    then Json.fail Conflict "history segment end changed")
;;

let pread file ~offset buffer =
  try Eio.File.pread_exact file ~file_offset:(Optint.Int63.of_int offset) [ buffer ] with
  | End_of_file -> Json.fail Corrupt_store "history segment changed while reading"
;;

let hash_chunk ctx chunk =
  Sha256.feed_bigstring ctx ~off:chunk.Cstruct.off ~len:chunk.len chunk.buffer
;;

let tag = function
  | Batch -> 1
  | Blob -> 2
;;

let kind_of_tag = function
  | 1 -> Batch
  | 2 -> Blob
  | _ -> Json.fail Corrupt_store "invalid history segment entry kind"
;;

let name kind digest = String.of_char (Char.of_int_exn (tag kind)) ^ digest

let check_entry bounds ~kind ~seen ~digest ~length ~base_error =
  (match kind with
   | Batch when length = 0 || length > bounds.batch_bytes ->
     Json.fail base_error "invalid history segment batch size"
   | Batch | Blob -> ());
  let key = name kind digest in
  if Hash_set.mem seen key then Json.fail base_error "duplicate history segment entry";
  Hash_set.add seen key
;;

let encode bounds expected_end entries =
  let count = List.length entries in
  if count = 0 then Json.fail Invalid_argument "empty history segment group";
  if count > bounds.entries
  then Json.fail Blocked "history segment group has too many entries";
  let count_prefix = Cstruct.create count_bytes in
  Cstruct.BE.set_uint32 count_prefix 0 (Int32.of_int_exn count);
  let seen = String.Hash_set.create () in
  let sections, locations, object_bytes, _, has_batch =
    List.fold
      entries
      ~init:([ count_prefix ], [], 0, expected_end + header_bytes + count_bytes, false)
      ~f:
        (fun
          (sections, locations, object_bytes, next_start, has_batch) (entry : entry) ->
        let length = String.length entry.bytes in
        if length > bounds.group_bytes - object_bytes
        then Json.fail Blocked "history segment group exceeds its byte limit";
        let hashed = Sha256.digest_string entry.bytes in
        let digest = Sha256.to_hex hashed in
        if not (String.equal digest entry.digest)
        then
          Json.fail Invalid_argument "history segment entry digest differs from its bytes";
        check_entry
          bounds
          ~kind:entry.kind
          ~seen
          ~digest
          ~length
          ~base_error:Invalid_argument;
        let prefix = Cstruct.create entry_header_bytes in
        Cstruct.set_uint8 prefix 0 (tag entry.kind);
        Cstruct.blit_from_string (Sha256.to_raw_string hashed) 0 prefix 1 checksum_bytes;
        Cstruct.BE.set_uint32 prefix (1 + checksum_bytes) (Int32.of_int_exn length);
        let offset = next_start + entry_header_bytes in
        let location = { kind = entry.kind; digest; offset; length } in
        ( Cstruct.of_string entry.bytes :: prefix :: sections
        , location :: locations
        , object_bytes + length
        , offset + length
        , has_batch || equal_kind entry.kind Batch ))
  in
  if not has_batch
  then Json.fail Invalid_argument "history segment group contains no batch";
  let body_bytes = count_bytes + (count * entry_header_bytes) + object_bytes in
  let new_end = expected_end + header_bytes + body_bytes + String.length footer in
  let body = List.rev sections in
  let checksum = List.fold body ~init:Sha256.empty ~f:hash_chunk |> Sha256.get in
  let header = Cstruct.create header_bytes in
  Cstruct.blit_from_string frame_magic 0 header 0 (String.length frame_magic);
  let size = Int32.of_int_exn body_bytes in
  Cstruct.BE.set_uint32 header 8 size;
  Cstruct.BE.set_uint32 header 12 (Int32.bit_not size);
  Cstruct.blit_from_string (Sha256.to_raw_string checksum) 0 header 16 checksum_bytes;
  (header :: body) @ [ Cstruct.of_string footer ], List.rev locations, new_end
;;

let append ?(profile = History) ?identity path ~expected_end entries =
  Disk.protect (fun () ->
    let bounds = bounds profile in
    if expected_end < 0
    then Json.fail Invalid_argument "invalid expected history segment offset";
    if frame_limit bounds > maximum_segment_bytes - expected_end
    then Json.fail Blocked "history segment address space is exhausted";
    let sections, locations, new_end = encode bounds expected_end entries in
    checked_file
      ?identity
      path
      (Eio.Path.with_open_out ~append:false ~create:`Never)
      (fun file ->
         if file_size file <> expected_end
         then Json.fail Conflict "history segment end changed before append";
         Eio.File.pwrite_all file ~file_offset:(Optint.Int63.of_int expected_end) sections;
         Eio.File.sync file;
         if file_size file <> new_end
         then Json.fail Conflict "history segment end changed during append");
    locations, new_end)
;;

let decode_length bounds header =
  let size = Cstruct.BE.get_uint32 header 8 in
  if
    (not (String.equal frame_magic (Cstruct.to_string ~len:8 header)))
    || not (Int32.equal (Int32.bit_not size) (Cstruct.BE.get_uint32 header 12))
  then Json.fail Corrupt_store "invalid history segment frame header";
  let size = Int32.to_int_exn size in
  if size < minimum_body_bytes || size > body_limit bounds
  then Json.fail Corrupt_store "invalid history segment frame length";
  size
;;

let decode_body bounds body ~body_offset =
  let count = Cstruct.BE.get_uint32 body 0 |> Int32.to_int_exn in
  if count < 1 || count > bounds.entries
  then Json.fail Corrupt_store "invalid history segment entry count";
  let body_bytes = Cstruct.length body in
  let seen = String.Hash_set.create () in
  let rec decode offset remaining object_bytes has_batch entries =
    if remaining = 0
    then (
      if offset <> body_bytes || not has_batch
      then Json.fail Corrupt_store "invalid history segment group contents";
      List.rev entries)
    else (
      if body_bytes - offset < entry_header_bytes
      then Json.fail Corrupt_store "history segment entry header exceeds frame";
      let kind = Cstruct.get_uint8 body offset |> kind_of_tag in
      let raw_digest = Cstruct.to_string body ~off:(offset + 1) ~len:checksum_bytes in
      let length =
        Cstruct.BE.get_uint32 body (offset + 1 + checksum_bytes) |> Int32.to_int_exn
      in
      let offset = offset + entry_header_bytes in
      if
        length < 0
        || length > body_bytes - offset
        || length > bounds.group_bytes - object_bytes
      then Json.fail Corrupt_store "history segment entry exceeds frame bounds";
      let slice = Cstruct.sub body offset length in
      let hashed = hash_chunk Sha256.empty slice |> Sha256.get in
      if not (String.equal raw_digest (Sha256.to_raw_string hashed))
      then Json.fail Corrupt_store "history segment entry checksum mismatch";
      let digest = Sha256.to_hex hashed in
      check_entry bounds ~kind ~seen ~digest ~length ~base_error:Corrupt_store;
      let location = { kind; digest; offset = body_offset + offset; length } in
      decode
        (offset + length)
        (remaining - 1)
        (object_bytes + length)
        (has_batch || equal_kind kind Batch)
        ((location, Cstruct.to_string slice) :: entries))
  in
  decode count_bytes count 0 false []
;;

let scan_file bounds file ~through ~f =
  let header = Cstruct.create header_bytes in
  let trailer = Cstruct.create (String.length footer) in
  let rec loop offset =
    if through - offset < header_bytes
    then offset
    else (
      pread file ~offset header;
      let body_bytes = decode_length bounds header in
      let body_offset = offset + header_bytes in
      if through - body_offset < body_bytes + Cstruct.length trailer
      then offset
      else (
        let trailer_offset = body_offset + body_bytes in
        let next = trailer_offset + Cstruct.length trailer in
        pread file ~offset:trailer_offset trailer;
        if not (String.equal footer (Cstruct.to_string trailer))
        then Json.fail Corrupt_store "invalid history segment frame footer";
        let body = Cstruct.create body_bytes in
        pread file ~offset:body_offset body;
        let checksum =
          hash_chunk Sha256.empty body |> Sha256.get |> Sha256.to_raw_string
        in
        if
          not
            (String.equal checksum (Cstruct.to_string ~off:16 ~len:checksum_bytes header))
        then Json.fail Corrupt_store "history segment frame checksum mismatch";
        f (decode_body bounds body ~body_offset);
        loop next))
  in
  loop 0
;;

let scan ?(profile = History) ?identity path ~through ~f =
  Disk.protect (fun () ->
    if through < 0 then Json.fail Invalid_argument "invalid history segment scan boundary";
    checked_file ?identity path Eio.Path.with_open_in (fun file ->
      if Optint.Int63.compare (Eio.File.size file) (Optint.Int63.of_int through) < 0
      then Json.fail Corrupt_store "history segment is shorter than the capture";
      if scan_file (bounds profile) file ~through ~f <> through
      then Json.fail Corrupt_store "history capture ends inside a segment frame"))
;;

let recover ?(profile = History) ?identity path ~f =
  Disk.protect (fun () ->
    checked_file
      ?identity
      path
      (Eio.Path.with_open_out ~append:false ~create:`Never)
      (fun file ->
         let through = file_size file in
         let valid_end = scan_file (bounds profile) file ~through ~f in
         if file_size file <> through
         then Json.fail Conflict "history segment changed during recovery";
         if valid_end < through
         then Eio.File.truncate file (Optint.Int63.of_int valid_end);
         (* A complete frame can survive an owner's interrupted sync. Stabilize the
         verified prefix before the caller may publish a recovered receipt. *)
         Eio.File.sync file;
         valid_end))
;;

let inspect ?(profile = History) ?identity path (location : location) ~f =
  Disk.protect (fun () ->
    if
      location.offset < 0
      || location.length < 0
      || location.length > (bounds profile).group_bytes
      || location.length > maximum_segment_bytes - location.offset
    then Json.fail Invalid_argument "invalid history segment extent";
    checked_file ?identity path Eio.Path.with_open_in (fun file ->
      let extent_end = location.offset + location.length in
      if Optint.Int63.compare (Eio.File.size file) (Optint.Int63.of_int extent_end) < 0
      then Json.fail Corrupt_store "history segment is shorter than the extent";
      let buffer = Cstruct.create (Int.min location.length (256 * 1024)) in
      let rec loop offset ctx =
        if offset = location.length
        then Sha256.get ctx |> Sha256.to_hex
        else (
          let chunk =
            Cstruct.sub
              buffer
              0
              (Int.min (Cstruct.length buffer) (location.length - offset))
          in
          pread file ~offset:(location.offset + offset) chunk;
          let ctx = hash_chunk ctx chunk in
          f offset chunk;
          loop (offset + Cstruct.length chunk) ctx)
      in
      if not (String.equal location.digest (loop 0 Sha256.empty))
      then Json.fail Corrupt_store "history segment extent checksum mismatch"))
;;
