open Core

type t

(** Immutable committed capture. Transactions are the already verified chain,
    newest first. The owner must keep [source_root] open/pinned until writing ends;
    this value retains immutable state/bytes, never a mutable Store.t reference. *)
val create
  :  state:State.t
  -> source_root:string
  -> descriptor:string
  -> head_bytes:string
  -> transactions:(string * string) list
  -> (t, Problem.t) Result.t

(** Add a frozen history capture; the enclosing source root remains pinned. *)
val with_history : t -> Session_store.Capture.t -> (t, Problem.t) Result.t

(** Attach the pinned extent map for planning blobs. A digest without an
    extent resolves to its existing loose file. Only the captured state
    determines which digests can be exported. *)
val with_planning_blobs : t -> File_content.Location.t String.Map.t -> t

val history_head : t -> string option
val workspace : t -> Id.Workspace.t
val revision : t -> int
val head : t -> string option

(** Render a full deterministic snapshot to a fresh staging directory. Invoke
    [check_cancelled] between files; [before_publish] must atomically reject
    cancellation or claim publication. Sync every file before the final rename.
    Readable history pages contain at most 100 events and 4096 UTF-8 preview bytes
    per event, with explicit omissions and links to complete verified blob bytes.
    Journal batches, planning transactions and blobs are materialized as logical
    portable files. Blob copies are hash-verified, including native extents.
    All readable additions participate in the export inventory and size bounds. *)
val write
  :  t
  -> fs:_ Eio.Path.t
  -> destination:string
  -> stage:string
  -> check_cancelled:(unit -> unit)
  -> before_publish:(unit -> unit)
  -> (Jsonaf.t, Problem.t) Result.t

(** The two manifest generations accepted at the export boundary. All members
    of a workspace-set export must use the same generation as its manifest. *)
module Format : sig
  type t =
    | Current
    | Released_6
  [@@deriving equal]

  val workspace_set : Jsonaf.t -> (t, Problem.t) Result.t
end

module Verified : sig
  type t

  val format : t -> Format.t
  val manifest : t -> Jsonaf.t
  val workspace : t -> Id.Workspace.t
  val revision : t -> int
  val head : t -> string option
  val history_head : t -> string option
end

(** Verify all listed files and reject missing/extra files, unsafe names, symlinks,
    partial exports or inconsistent descriptor/head metadata. Accepts complete current and released format-6 exports. Limits: 64MiB manifest, 500k files/directories,
    1GiB per projection, 4GiB aggregate. Canonical transaction/domain validation is
    separately required when restoring, through Store.open_existing. *)
val verify : fs:_ Eio.Path.t -> directory:string -> (Verified.t, Problem.t) Result.t

(** Compare the portable inventory against a replayed store capture. Rejects
    extra transactions/blobs as well as missing canonical data. *)
val validate_canonical : Verified.t -> snapshot:t -> (unit, Problem.t) Result.t

(** Copy only canonical portable data into a fresh staging root. Rehash each copied
    file against the verified manifest; never copy private .local files. Caller
    must recover/validate that staging workspace before publishing it. *)
val copy_portable
  :  Verified.t
  -> fs:_ Eio.Path.t
  -> destination:string
  -> (unit, Problem.t) Result.t
