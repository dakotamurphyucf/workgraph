open Core

type t

type receipt =
  { request_hash : string
  ; response : Jsonaf.t
  }

(** An opened store exclusively owns its workspace directory until [close].
    All operations on a store run on the persistence domain. Paths are absolute.
    Canonical data directories must be real directories, including on later
    guarded operations; replacement by symlinks fences the opened store.
    An unsuccessful or canceled open releases its writer lock before returning
    or propagating the exception.
    [create] requires a nonexistent root with an existing parent, or an installed
    root bearing the same private creation marker. Its secure token must already
    belong to a synced registry intent. Only that token's staging tree is resumed;
    installed workspace content is never rewritten by a retry. *)
val create
  :  fs:Eio.Fs.dir_ty Eio.Path.t
  -> root:string
  -> workspace:Id.Workspace.t
  -> name:string
  -> creation_token:string
  -> (unit, Problem.t) Result.t

(** A released format-6 workspace is upgraded in place under its writer lock.
    Both committed chains and referenced files are checked before the descriptor
    is durably replaced. Existing heads and receipts retain their identities. *)
val open_existing
  :  sw:Eio.Switch.t
  -> fs:Eio.Fs.dir_ty Eio.Path.t
  -> root:string
  -> (t * State.t, Problem.t) Result.t

(** Verify and replay the same durable state, deferring derived lexical postings
    to the daemon's search domain. [validate] runs on the persistence domain under
    the writer lock after replay and before an upgrade is published. It may inspect
    identity and ancestry and raise [Json.Decode_error] to reject the open. It
    must finish without changing the workspace or retaining the store. *)
val open_existing_for_daemon
  :  validate:(t -> State.t -> unit)
  -> sw:Eio.Switch.t
  -> fs:Eio.Fs.dir_ty Eio.Path.t
  -> root:string
  -> (t * State.t, Problem.t) Result.t

val close : t -> unit

(** Read the durable workspace descriptor without upgrading it. The writer lock
    is required to change a profile. An open daemon owner therefore makes
    [set_capacity] return Conflict. Setting capacity on a released format-6
    workspace verifies it before publishing the format-8 descriptor and profile.
    The new limit applies when the workspace next opens. *)
val read_capacity
  :  fs:Eio.Fs.dir_ty Eio.Path.t
  -> root:string
  -> (Admission.Profile.t, Problem.t) Result.t

val set_capacity
  :  sw:Eio.Switch.t
  -> fs:Eio.Fs.dir_ty Eio.Path.t
  -> root:string
  -> Admission.Profile.t
  -> (unit, Problem.t) Result.t

(** Process-local cache identity, changes on every open; never persisted. *)
val cache_generation : t -> int

val root : t -> string
val head : t -> string option

(** Last committed cached journal ancestor; available for closing a fenced store. *)
val known_history_head : t -> string option

val known_history_sequence : t -> int

(** Checks the verified authoritative chain held by this opened store; orphan
    transaction files cannot establish ancestry. Linear in retained transactions. *)
val has_ancestor : t -> digest:string -> bool

val receipt : t -> key:string -> receipt option
val lookup_receipt : t -> key:string -> (receipt option, Problem.t) Result.t

type commit_group

type group_add_error =
  | Group_full
  | Transaction_rejected of Problem.t

(** Copy the current publication cursor, receipts and immutable history capture
    on the persistence owner. The dispatcher can use the result during serial
    preparation without accessing the opened store. *)
val begin_commit_group
  :  ?limits:Planning_group_limits.t
  -> t
  -> (commit_group, Problem.t) Result.t

(** Includes receipts for members already added to the group. Receipt responses
    for those members remain provisional until [commit_group] succeeds. *)
val group_receipt : commit_group -> key:string -> receipt option

(** Whether the group has already reached either bound. Adding a member may
    still exceed the byte bound when this returns [false]. *)
val commit_group_at_capacity : commit_group -> bool

(** The immutable group follows the supplied planning limits, defaulting to 64
    transactions, 4 MiB of canonical transaction bytes and 32 MiB of combined
    transaction and inline object bytes. [prepared]
    must follow the exact preceding candidate, or
    the starting state for an empty group. Validates and encodes the individual
    transaction with its actual predecessor. The returned response is provisional.
    A [Group_full] candidate may be prepared again against the published state
    in a subsequent group. *)
val add_to_commit_group
  :  commit_group
  -> prepared:State.prepared
  -> key:string
  -> request_hash:string
  -> (commit_group * Jsonaf.t, group_add_error) Result.t

(** On the persistence owner, require the original open store and publication
    cursor. Append one authoritative frame containing all members and their
    inline objects. After the segment sync, publish the logical HEAD and exact
    receipts. First activation and adoption of loose objects have separate
    durability checks. Empty groups do no I/O. Cancellation propagates. An
    interrupted journal publication fences the store until recovery.
    [on_buffer_admission] offers a private history prefix only during journal
    I/O, after validation and any loose object adoption have completed. *)
val commit_group
  :  ?on_buffer_admission:(Session_store.Buffer_admission.t -> unit)
  -> t
  -> commit_group
  -> (unit, Problem.t) Result.t

(** [prepared] must come from this store's latest recovered/published state.
    Rejects a different workspace/revision, invalid receipt identity, or duplicate
    receipt before publication. The dispatcher owns pairing the exact immutable
    state root with this store; arbitrary same-revision forks are not merge inputs.
    Cancellation propagates. Once journal publication begins, an interrupted
    attempt fences the store until close and recovery. [on_buffer_admission]
    follows the same lifetime as in [commit_group]. *)
val commit
  :  ?on_buffer_admission:(Session_store.Buffer_admission.t -> unit)
  -> t
  -> prepared:State.prepared
  -> key:string
  -> request_hash:string
  -> (Jsonaf.t, Problem.t) Result.t

(** On the persistence owner, include a captured history check for linked active
    sessions. Candidates are observations and are revalidated at publication. *)
val ticket_retention_candidates
  :  t
  -> state:State.t
  -> cutoff_unix_ms:int64
  -> (Ticket_retention.Candidate.t list, Problem.t) Result.t

(** Install and verify immutable archive projections under an absolute destination,
    then append the planning marker. The exact source capture must still be
    published. All other graph and history references remain authoritative. *)
val archive_tickets
  :  t
  -> state:State.t
  -> destination:string
  -> candidates:Ticket_retention.Candidate.t list
  -> cutoff_unix_ms:int64
  -> actor:Id.Actor.t
  -> timestamp:string
  -> (State.t * Ticket_retention.Report.t, Problem.t) Result.t

(** Read the latest published cold projection, including after reopening, verifying its digest and stable identity.
    An unavailable external archive does not block ordinary current ticket reads. *)
val read_ticket_archive
  :  t
  -> state:State.t
  -> destination:string
  -> ticket:Id.Ticket.t
  -> (Jsonaf.t, Problem.t) Result.t

val read_blob : t -> digest:string -> (string, Problem.t) Result.t

val read_blob_range
  :  t
  -> digest:string
  -> offset:int
  -> length:int
  -> (string * int, Problem.t) Result.t

(** Private upload state is owned by this store's worker domain. Publication uses
    [commit] after [finish_upload] installs verified bytes. Finish can be retried
    until the durable receipt is returned; [forget_upload] then drops local state. *)
val begin_upload
  :  t
  -> now_unix_ms:int64
  -> id:Id.Upload.t
  -> actor:Id.Actor.t
  -> size_bytes:int
  -> digest:string
  -> (Jsonaf.t, Problem.t) Result.t

val upload_chunk
  :  t
  -> now_unix_ms:int64
  -> id:Id.Upload.t
  -> actor:Id.Actor.t
  -> offset:int
  -> bytes:string
  -> (Jsonaf.t, Problem.t) Result.t

val upload_status
  :  t
  -> id:Id.Upload.t
  -> actor:Id.Actor.t
  -> (Jsonaf.t, Problem.t) Result.t

(** Complete bounded ephemeral staging snapshot; metadata is workspace-visible. *)
val list_uploads : t -> now_unix_ms:int64 -> (Jsonaf.t, Problem.t) Result.t

val abort_upload : t -> id:Id.Upload.t -> actor:Id.Actor.t -> (unit, Problem.t) Result.t

val finish_upload
  :  t
  -> id:Id.Upload.t
  -> actor:Id.Actor.t
  -> (string * int, Problem.t) Result.t

val forget_upload : t -> id:Id.Upload.t -> unit

(** On the persistence owner, extract current text versions: at most 32 files,
    64KiB per file and 1MiB total. Invalid UTF-8 is reported. The open store
    retains a bounded prefix cache outside authoritative state. Hits require
    the same digest, byte budget and regular-file identity, size and change
    timestamps. Packed misses verify the extent digest. Loose misses read the
    bounded range, as for other loose range reads. *)
val extract_search_texts
  :  t
  -> resources:Resource.t list
  -> (Search.Text.t list, Problem.t) Result.t

(** The same extracted texts with shared per-prefix candidate-filter memos.
    Search workers build immutable filters from the captured text. A capture
    holds its own references and remains valid after cache eviction or close.
    It retains neither the store nor a backing file. *)
val capture_search_texts
  :  t
  -> resources:Resource.t list
  -> (Search.Text.Capture.t, Problem.t) Result.t

val export : t -> state:State.t -> destination:string -> (Jsonaf.t, Problem.t) Result.t
val capture : t -> state:State.t -> (Snapshot.t, Problem.t) Result.t

(** Rebuild an earlier revision from this store's verified authoritative chain.
    Used to retry interrupted exports without changing their captured identity. *)
val capture_at : t -> revision:int -> (Snapshot.t, Problem.t) Result.t

(** Guarded access on the persistence owner.
    The callback must not retain the mutable journal outside this operation. *)
val with_history
  :  t
  -> f:(Session_store.t -> ('a, Problem.t) Result.t)
  -> ('a, Problem.t) Result.t

(** In-memory owner guard for buffered preparation. [validate] checks the
    authoritative workspace files before returning a durable receipt or using a
    disk-backed reference. The pending group revalidates before publishing. *)
val with_buffered_history
  :  t
  -> f:(Session_store.t -> validate:(unit -> unit) -> ('a, Problem.t) Result.t)
  -> ('a, Problem.t) Result.t

(** Flush this workspace's bounded accepted history group on the persistence
    owner. Returns whether committed history advanced. [on_before_publish]
    observes the preceding durable capture after both owners verify it. *)
val flush_buffered_history
  :  t
  -> ?on_before_publish:(Session_store.Capture.t -> unit)
  -> unit
  -> (bool, Problem.t) Result.t

(** Detach an immutable buffered history I/O plan on the planning storage
    owner. Keep the store open and apply the persistence outcome on the same
    owner before closing its root lock. *)
val start_buffered_history_flush
  :  t
  -> (Session_store.Buffered_flush.t option, Problem.t) Result.t

val finish_buffered_history_flush
  :  t
  -> Session_store.Buffered_flush.t
  -> (Session_store.Buffered_flush.persisted, Problem.t) Result.t
  -> (bool, Problem.t) Result.t * int

val history_capture : t -> (Session_store.Capture.t, Problem.t) Result.t

val prepare_history_archive
  :  t
  -> destination:string
  -> sessions:Session_id.Set.t
  -> max_bytes:int
  -> (Session_store.Cold.plan option, Problem.t) Result.t

val publish_history_archive
  :  t
  -> Session_store.Cold.plan
  -> Session_store.Cold.staged
  -> validate:(unit -> unit)
  -> (Jsonaf.t, Problem.t) Result.t

val reclaim_history_archive : t -> (unit, Problem.t) Result.t

(** Worker-only guarded snapshot of transaction, journal and private upload
    admission counters. Does not walk disk or report physical free space. *)
val admission : t -> (Admission.t list, Problem.t) Result.t

(** Worker-owned cached counters for advisory health. Constant bounded work; no
    filesystem I/O, graph traversal or integrity probe. Closed/fenced owners
    reject. A later mutation still performs every authoritative admission check. *)
val cached_admission : t -> (Admission.t list, Problem.t) Result.t

val capture_at_history
  :  t
  -> revision:int
  -> history_head:string option
  -> (Snapshot.t, Problem.t) Result.t

(** Advisory liveness observations never renew durable ownership. *)
val heartbeat
  :  t
  -> run:Id.Run.t
  -> actor:Id.Actor.t
  -> now_unix_ms:int64
  -> (Jsonaf.t, Problem.t) Result.t

val heartbeat_get : t -> run:Id.Run.t -> (Jsonaf.t, Problem.t) Result.t
val flush_heartbeats : t -> (unit, Problem.t) Result.t
val heartbeat_observations : t -> ((Id.Run.t * int64) list, Problem.t) Result.t
