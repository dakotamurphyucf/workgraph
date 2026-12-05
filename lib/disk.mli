open Core

val protect : (unit -> 'a) -> ('a, Problem.t) Result.t
val unwrap : ('a, Problem.t) Result.t -> 'a
val absolute : string -> unit
val read : _ Eio.Path.t -> string
val read_with_limit : _ Eio.Path.t -> max_bytes:int -> string
val write_new : _ Eio.Path.t -> string -> unit
val replace : _ Eio.Path.t -> string -> unit

(** Sync an existing regular file without replacing or truncating it. The
    persistence owner must hold the writer lock and separately sync its parent
    to adopt a potentially unpublished directory entry. *)
val sync_existing : _ Eio.Path.t -> unit

(** Create a private directory if absent and sync its parent before returning.
    A concurrent creator is accepted only if the resulting entry is a real
    directory. Symlinks/other entries reject; unrelated I/O errors and cancellation
    propagate. Existing real directories are left unchanged. *)
val ensure_directory : _ Eio.Path.t -> unit

(** Reject missing directories, symlinks and other entry kinds. Raises
    Json.Decode_error Corrupt_store; callers normally use [protect]. *)
val require_directory : _ Eio.Path.t -> unit
