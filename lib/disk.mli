open Core

val protect : (unit -> 'a) -> ('a, Problem.t) Result.t
val unwrap : ('a, Problem.t) Result.t -> 'a
val absolute : string -> unit
val parent : 'a Eio.Path.t -> 'a Eio.Path.t
val read : _ Eio.Path.t -> string
val read_with_limit : _ Eio.Path.t -> max_bytes:int -> string
val write_new : _ Eio.Path.t -> string -> unit
val replace : _ Eio.Path.t -> string -> unit

(** Choose a fresh temporary path beside [basename]. [write] must create the
    file exclusively, verify its bytes and sync it. The directory owner can
    then rename it and sync the directory with other verified entries. *)
val stage_file
  :  'dir Eio.Path.t
  -> basename:string
  -> write:('dir Eio.Path.t -> unit)
  -> 'dir Eio.Path.t

(** The persistence owner must serialize all mutations of the directory and
    keep it pinned against replacement throughout the call. Stage and sync each
    file, sync the directory, rename each file and sync the directory again.
    Refuses duplicate basenames, path separators, NUL and the special names [.]
    and [..] before writing. An empty list syncs the directory, including any
    installed entries the owner verified and synced separately. A failed call
    can leave staged or renamed files. *)
val replace_entries : _ Eio.Path.t -> files:(string * string) list -> unit

(** Publish entries in a writer-owned directory. Each temporary file is synced
    before rename. A single directory sync makes all the final names durable.
    Temporary names have no recovery meaning. On failure the caller must keep
    the previously published head or fence an uncertain head replacement.
    An empty list syncs the directory to adopt previously installed files. *)
val publish_entries : _ Eio.Path.t -> files:(string * string) list -> unit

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
