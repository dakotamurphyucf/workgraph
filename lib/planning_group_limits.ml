open Core

type t =
  { max_members : int
  ; max_transaction_bytes : int
  ; max_frame_bytes : int
  }

let mebibyte = 1024 * 1024
let maximum_members = 1024
let maximum_transaction_bytes = 64 * mebibyte
let maximum_frame_bytes = 128 * mebibyte
let maximum_single_transaction_bytes = 4 * mebibyte

let default =
  { max_members = 64
  ; max_transaction_bytes = maximum_single_transaction_bytes
  ; max_frame_bytes = 32 * mebibyte
  }
;;

let max_members t = t.max_members
let max_transaction_bytes t = t.max_transaction_bytes
let max_frame_bytes t = t.max_frame_bytes

let create
      ?(max_members = default.max_members)
      ?(max_transaction_bytes = default.max_transaction_bytes)
      ?(max_frame_bytes = default.max_frame_bytes)
      ()
  =
  Json.decode (fun () ->
    let check value maximum name =
      if value <= 0 || value > maximum
      then Json.fail Invalid_argument (sprintf "%s must be between 1 and %d" name maximum)
    in
    check max_members maximum_members "planning group write count";
    check
      max_transaction_bytes
      maximum_transaction_bytes
      "planning group transaction bytes";
    check max_frame_bytes maximum_frame_bytes "planning group combined bytes";
    { max_members; max_transaction_bytes; max_frame_bytes })
;;
