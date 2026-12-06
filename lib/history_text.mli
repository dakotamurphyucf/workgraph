open Core

(** Validate complete UTF-8 from a regular immutable blob using <=256KiB
    buffers. Cancellation propagates and malformed text is Invalid_argument. *)
val validate : _ Eio.Path.t -> (unit, Problem.t) Result.t

(** Stream UTF-8 validation over exactly the captured logical bytes. The
    digest and size are returned only when the same read is valid UTF-8. *)
val inspect_location
  :  File_content.Location.t
  -> root:_ Eio.Path.t
  -> (string * int, Problem.t) Result.t
