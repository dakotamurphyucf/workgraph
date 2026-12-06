open Core

module Location : sig
  (** An immutable logical file at a safe path relative to a pinned root. An
      extent names a bounded byte range of an append-only regular file. *)
  type t

  val loose : relative:string -> (t, Problem.t) Result.t
  val extent : relative:string -> offset:int -> length:int -> (t, Problem.t) Result.t

  (** Workspace-relative physical path, when this is an ordinary location. *)
  val relative : t -> string option

  (** An archive object has an absolute trusted destination and a validated
      relative path. An absent destination reports [Storage_unavailable]. *)
  val archive : directory:string -> relative:string -> (t, Problem.t) Result.t

  (** Observe the current physical location of the same immutable object. An
      in-progress IO operation holds its opened file. If publication removes
      a source before it opens, retry on the new location once. The caller
      verifies logical identity using the returned hash and length. *)
  val redirected : t -> lookup:(unit -> t option) -> t

  (** Hash exactly the logical file bytes. An enclosing file may grow past a
      captured extent during inspection. Missing or truncated bytes fail. *)
  val inspect
    :  t
    -> root:_ Eio.Path.t
    -> max_bytes:int
    -> (string * int, Problem.t) Result.t

  (** Visit chunks in ascending logical byte order while hashing. [f] borrows
      each chunk for read-only use until it returns. The caller must verify the
      returned identity before using observations. *)
  val inspect_chunks
    :  t
    -> root:_ Eio.Path.t
    -> max_bytes:int
    -> f:(int -> Cstruct.t -> unit)
    -> (string * int, Problem.t) Result.t

  (** Hash the logical file and return a range of at most 256 KiB from the same
      pass. [offset] is relative to that file, including for an extent. *)
  val inspect_range
    :  t
    -> root:_ Eio.Path.t
    -> max_bytes:int
    -> expected_size:int
    -> offset:int
    -> length:int
    -> (string * int * string, Problem.t) Result.t

  (** Materialize the logical file at a fresh destination. Sync the copied bytes
      and parent directory. The caller verifies the returned digest and size. *)
  val copy
    :  t
    -> root:_ Eio.Path.t
    -> dst:_ Eio.Path.t
    -> max_bytes:int
    -> (string * int, Problem.t) Result.t

  (** Sync a fresh temporary copy. The owner verifies the returned identity
      before renaming it, then syncs the directory to publish the final name. *)
  val stage_copy
    :  t
    -> root:_ Eio.Path.t
    -> dst:_ Eio.Path.t
    -> max_bytes:int
    -> (string * int, Problem.t) Result.t
end

(** Streaming regular-file IO with explicit byte limits, no symlinks, and at most
    256KiB scratch buffers. Limits must be positive and at most 1GiB. Expected IO
    errors use Results; external cancellation propagates. Copy creates a fresh
    destination, syncing bytes and the parent directory. *)
val inspect : _ Eio.Path.t -> max_bytes:int -> (string * int, Problem.t) Result.t

(** Hash the whole file and copy a range from the same pass, so the caller
    verifies the exact bytes returned. Range is bounded as for [read_range]. *)
val inspect_range
  :  _ Eio.Path.t
  -> max_bytes:int
  -> expected_size:int
  -> offset:int
  -> length:int
  -> (string * int * string, Problem.t) Result.t

val copy
  :  _ Eio.Path.t
  -> dst:_ Eio.Path.t
  -> max_bytes:int
  -> (string * int, Problem.t) Result.t

val read_range
  :  _ Eio.Path.t
  -> max_bytes:int
  -> offset:int
  -> length:int
  -> (string * int, Problem.t) Result.t
