open Core

type t

module Capture : sig
  type t

  (** Immutable capture owns metadata and verified file inventory, never store
      mutation. Owner pins the enclosing Store root throughout export/read. *)
  val workspace : t -> Id.Workspace.t

  val head : t -> string option
  val head_bytes : t -> string
  val sequence : t -> int

  (** Current or one of the last eight verified predecessor states. Each
      predecessor shares immutable data and does not retain its own history. *)
  val recent_capture : t -> string option -> t option

  (** Membership in the verified ancestor chain; no filesystem access. *)
  val contains_head : t -> string option -> bool

  (** Retained canonical batch bytes, used as a cache admission weight; this is
      not an estimate of OCaml heap size. *)
  val metadata_bytes : t -> int

  val hot_metadata_bytes : t -> int
  val hot_commits : t -> int
  val cold_sessions : t -> Session_id.Set.t
  val session : t -> Session_id.t -> Session.t option
  val sessions : t -> Session.t list
  val upper_bound : t -> session:Session_id.t -> int
  val has_session : t -> Session_id.t -> bool

  (** Look up a contiguous committed event by its 1-based session sequence without
      materializing the transcript. Returns [None] outside the capture. *)
  val event_at : t -> session:Session_id.t -> sequence:int -> Session_event.t option

  (** Ascending captured session events with sequences greater than [after]
      and at most [through]. Traversal starts directly at the lower bound. *)
  val events_between
    :  t
    -> session:Session_id.t
    -> after:int
    -> through:int
    -> Session_event.t Sequence.t

  (** Number of distinct portable files, including batch and blob objects. *)
  val file_count : t -> int

  (** Number of retained native extent mappings, for cache admission weights. *)
  val extent_count : t -> int

  val events : t -> session:Session_id.t -> Session_event.t list
  val event : t -> Session.Event_ref.t -> (Session_event.t, Problem.t) Result.t
  val portable_files : t -> (string * string * int) list

  (** Resolve an exact logical object of this immutable capture to its live
      loose file or immutable extent. The caller pins the root while reading. *)
  val portable_file
    :  t
    -> relative:string
    -> (File_content.Location.t, Problem.t) Result.t

  val blob
    :  t
    -> Session_event.Blob_ref.t
    -> (File_content.Location.t, Problem.t) Result.t

  (** Durable journal audit metadata, newest first. Contains sequence bounds and
      captured scopes and each verified batch digest, never transcript/payload
      bytes. The digest binds feed lineage to exact committed content.
      Timestamp is empty when
      the journal did not record one; actor comes from actor-scoped receipt key. *)
  val activity : t -> Jsonaf.t list

  val to_json : t -> Jsonaf.t
end

(** Only the persistence owner holding Store's exclusive root lock may open/use
    this module. A portable loose history can seed the logical journal. New
    mutations append to the active journal segment. Replay verifies the
    complete committed prefix before exposing receipts. A failed write fences
    further owner operations until reopen. Cancellation propagates. *)
val open_existing
  :  fs:Eio.Fs.dir_ty Eio.Path.t
  -> root:string
  -> workspace:Id.Workspace.t
  -> (t, Problem.t) Result.t

(** On the persistence owner, resolve a committed planning blob when a history
    reference has neither a captured history location nor a loose file. A new
    history adoption embeds verified bytes when they fit. Overflow is
    installed as a durable loose blob before the history frame is synced.
    Captured reads and replay need no planning callback. *)
val open_with_planning_blob_lookup
  :  fs:Eio.Fs.dir_ty Eio.Path.t
  -> root:string
  -> workspace:Id.Workspace.t
  -> planning_blob_location:(digest:string -> File_content.Location.t option)
  -> (t, Problem.t) Result.t

val open_with_capacity
  :  capacity:Admission.Profile.t
  -> fs:Eio.Fs.dir_ty Eio.Path.t
  -> root:string
  -> workspace:Id.Workspace.t
  -> planning_blob_location:(digest:string -> File_content.Location.t option)
  -> (t, Problem.t) Result.t

module For_testing : sig
  (** Override the segment rotation threshold without changing the disk format. *)
  val open_existing
    :  segment_limit_bytes:int
    -> fs:Eio.Fs.dir_ty Eio.Path.t
    -> root:string
    -> workspace:Id.Workspace.t
    -> (t, Problem.t) Result.t
end

(** Worker-owned last committed in-memory ancestor, readable even when fenced.
    Used for close/recovery baselines and comparing publication before/after a
    serialized history mutation. Does not verify current disk state or authorize
    writes; an unchanged head also identifies exact receipt retries. *)
val last_committed_head : t -> string option

val last_committed_sequence : t -> int

(** On the persistence owner, check open/fenced state and capture exact journal
    admission counters. Independent from planning transaction revisions. *)
val admission : t -> (Admission.t list, Problem.t) Result.t

(** Worker-owned last committed counters, without filesystem probing. A fenced
    owner rejects; reads do not validate external directory/head changes. Advisory
    health only; commit/open retain authoritative integrity/admission checks. *)
val cached_admission : t -> (Admission.t list, Problem.t) Result.t

(** Copy the last committed immutable capture on the persistence owner. Rejects
    a fenced owner. For planning group preparation only; publication must check
    the authoritative history with [capture]. *)
val cached_capture : t -> (Capture.t, Problem.t) Result.t

val capture : t -> (Capture.t, Problem.t) Result.t
val capture_at : t -> head:string option -> (Capture.t, Problem.t) Result.t

(** Resolve an ancestor of an immutable capture without accessing the mutable
    journal owner. The caller must pin the root against close/restore throughout
    this operation. Current, recent and empty captures require no replay. Cold heads verify
    their complete durable chain and blobs on the calling read worker. *)
val resolve_capture
  :  Capture.t
  -> fs:Eio.Fs.dir_ty Eio.Path.t
  -> root:string
  -> head:string option
  -> (Capture.t, Problem.t) Result.t

val get : t -> session:Session_id.t -> (Session.t, Problem.t) Result.t

val create
  :  t
  -> Session.t
  -> key:string
  -> request_hash:string
  -> (Jsonaf.t, Problem.t) Result.t

val archive
  :  t
  -> session:Session_id.t
  -> key:string
  -> request_hash:string
  -> (Jsonaf.t, Problem.t) Result.t

(** 1..128 events, <=16MiB inline bytes; entire batch committed atomically.
    Same client ID/content is deduplicated across batches; changed content fails.
    Actor-scoped key and request_hash provide exact lost-acknowledgement retries.
    [now_unix_ms] is a nonnegative server observation in epoch milliseconds,
    persisted with this batch. New events update session last-event time; a
    dedup-only batch or exact retry preserves it. Omission records unknown time
    for migrated/library inputs. Success includes durable:true and the session
    sequence watermark. [on_before_publish] observes the preceding verified
    immutable capture on the persistence owner before a new append writes. *)
val append
  :  t
  -> session:Session_id.t
  -> actor:Id.Actor.t
  -> ?run:Id.Run.t
  -> ?now_unix_ms:int64
  -> ?on_before_publish:(Capture.t -> unit)
  -> inputs:Session_event.Input.t list
  -> key:string
  -> request_hash:string
  -> unit
  -> (Jsonaf.t, Problem.t) Result.t

(** Prepare an append on the persistence owner against the unpublished prefix.
    A new or pending receipt carries [durable:false]; committed exact retries
    carry the original durable receipt. Neither captures nor committed receipt
    lookups see pending work. Limits account for encoded batches and retained
    inline bytes. Planning adoptions retain immutable locations until the
    worker embeds or copies the bytes. [available_bytes] is the daemon-wide
    remaining budget.
    [validate] checks the enclosing workspace before any disk-backed acceptance
    or durable receipt. New inline-only appends can accept from in-memory state. *)
val buffer_append
  :  t
  -> session:Session_id.t
  -> actor:Id.Actor.t
  -> ?run:Id.Run.t
  -> ?now_unix_ms:int64
  -> inputs:Session_event.Input.t list
  -> key:string
  -> request_hash:string
  -> available_bytes:int
  -> ?validate:(unit -> unit)
  -> unit
  -> (Jsonaf.t, Problem.t) Result.t

(** Current pending bytes on the persistence owner, including any group in
    publication. Zero when empty. *)
val buffered_bytes : t -> int

(** A private unpublished prefix offered during a planning journal write.
    The dispatcher calls [try_append] serially from its own domain. Only
    buffered appends that can be prepared in memory are admitted. *)
module Buffer_admission : sig
  type t

  (** Returns [None] if the window has closed, any input refers to an existing
      blob, or normal disk validation is required. A successful receipt always has
      [durable:false] and carries the updated total byte charge, including any
      detached flush. A deferred or rejected append does not change the prefix. *)
  val try_append
    :  t
    -> session:Session_id.t
    -> actor:Id.Actor.t
    -> ?run:Id.Run.t
    -> ?now_unix_ms:int64
    -> inputs:Session_event.Input.t list
    -> key:string
    -> request_hash:string
    -> available_bytes:int
    -> unit
    -> (Jsonaf.t * int, Problem.t) Result.t option
end

(** On the persistence owner, offer a buffered admission window before [f] if the
    journal is unfenced. The owner makes no other use of this journal while the
    window is open. On every exit the owner closes the handle and installs its
    accepted prefix. [on_open] must publish the handle without waiting on the
    dispatcher. Neither [f] nor [on_open] may otherwise use the journal. *)
val with_buffer_admission
  :  t
  -> on_open:(Buffer_admission.t -> unit)
  -> f:(unit -> 'a)
  -> 'a

(** Serialize installation/adoption of files in the shared [blobs] directory
    with a detached history flush. Report expected failures as results. *)
val with_blob_installation
  :  t
  -> f:(unit -> ('a, Problem.t) Result.t)
  -> ('a, Problem.t) Result.t

(** A private immutable filesystem plan. Only one plan per owner may be active.
    The caller pins the enclosing root through [persist] and owner completion. *)
module Buffered_flush : sig
  type t
  type persisted

  val persist : t -> (persisted, Problem.t) Result.t
end

(** Validate and detach the earliest pending group on the store owner. A
    detached group counts toward admission until it finishes. *)
val start_buffered_flush
  :  t
  -> ?validate:(unit -> unit)
  -> unit
  -> (Buffered_flush.t option, Problem.t) Result.t

(** Apply a detached group's persistence outcome on the same owner. The
    commit installs its capture and exact receipts. Failure fences the owner
    and discards any later volatile appends based on that group. *)
val finish_buffered_flush
  :  t
  -> Buffered_flush.t
  -> (Buffered_flush.persisted, Problem.t) Result.t
  -> (bool, Problem.t) Result.t

(** Publish the bounded pending prefix in FIFO order. A steady inline-only
    group requires one segment sync. Newly referenced loose blobs are made
    durable before the frame refers to them. Successful publication makes
    each original receipt visible.
    An unsuccessful flush fences history until recovery. [on_before_publish]
    sees the preceding immutable capture after [validate] and verification. *)
val flush_buffered
  :  t
  -> ?validate:(unit -> unit)
  -> ?on_before_publish:(Capture.t -> unit)
  -> unit
  -> (bool, Problem.t) Result.t

val lookup_receipt
  :  t
  -> key:string
  -> request_hash:string
  -> (Jsonaf.t option, Problem.t) Result.t

val read_blob_range
  :  t
  -> Session_event.Blob_ref.t
  -> offset:int
  -> length:int
  -> (string * int, Problem.t) Result.t

(** Range reader for worker-owned immutable captures; validates identity first. *)
val read_capture_blob
  :  Capture.t
  -> fs:_ Eio.Path.t
  -> root:string
  -> Session_event.Blob_ref.t
  -> offset:int
  -> length:int
  -> (string * int, Problem.t) Result.t

(** Read and verify a committed inline blob held in a segment. The caller may
    use the bounded bytes to install a loose object for a planning reference.
    Returns [None] when the digest has no committed segment extent. *)
val inline_blob_for_planning : t -> digest:string -> (string option, Problem.t) Result.t

module Cold : sig
  type estimate =
    { commits : int
    ; metadata_bytes : int
    ; reclaimable_bytes : int
    ; copy_bytes : int
    }

  (** Advisory cohort estimate. Shared or independently owned loose blobs are
      excluded from [reclaimable_bytes]. The same digest is counted only once
      across selected sessions. [copy_bytes] includes canonical metadata, all
      distinct cohort blobs and each segment that requires a local rewrite. *)
  val estimate : Capture.t -> sessions:Session_id.Set.t -> estimate

  type plan
  type staged

  (** Snapshot a bounded retention job on the persistence owner, sealing the
      active segment first when necessary. Selected sessions must be archived. *)
  val prepare
    :  t
    -> destination:string
    -> sessions:Session_id.Set.t
    -> max_bytes:int
    -> (plan option, Problem.t) Result.t

  (** Copy and independently verify archive objects and local replay checkpoints.
      Can run on another domain while the source workspace remains pinned. *)
  val copy : plan -> (staged, Problem.t) Result.t

  (** On the persistence owner, revalidate the capture and eligibility, make
      the verified manifest authoritative, then reclaim superseded segments. *)
  val publish
    :  t
    -> plan
    -> staged
    -> validate:(unit -> unit)
    -> (Jsonaf.t, Problem.t) Result.t

  (** Resume deletion of retired checkpoint sources after an interruption.
      Existing sources are removed only after re-verifying the archive. *)
  val reclaim : t -> (unit, Problem.t) Result.t
end
