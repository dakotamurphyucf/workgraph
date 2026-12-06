open Core

type t

(** Rebuildable in-memory index over authoritative searchable blobs. Use an index
    on one worker and for one open root generation, until close/restore. Captures in that
    generation form one append-only lineage and can be queried in any order.
    Rebuild extends each session's indexed prefix only as far as the capture
    requires. Source journal/blobs remain authoritative.

    The index retains up to 16 MiB of verified text across 16,384 digests and
    at most 32 KiB per document. Up to 32,768 additional 256-byte trigram
    filters can reject impossible matches. Exact searches outside the text
    cache verify source blobs in chunks of at most 256 KiB, sharing up to 128
    verified matches or misses by digest within each page. The index can also
    remember up to 256 session/literal prefixes verified to have no match.
    Coverage metadata grows with the number of indexed sessions and
    unsearchable events under the journal admission limits. *)
val create : fs:Eio.Fs.dir_ty Eio.Path.t -> root:string -> t

type progress =
  | Complete
  | Incomplete

(** Advance at most [max_events] previously unseen events. An omitted [session]
    rotates between unfinished sessions across calls. A supplied [session] limits
    work to that session. Only fully processed events advance their watermarks.
    Cold sessions are excluded by default. If requested, indexing tracks their
    metadata without populating the cached text and filters. *)
val advance
  :  t
  -> Session_store.Capture.t
  -> ?session:Session_id.t
  -> ?include_cold:bool
  -> max_events:int
  -> unit
  -> (progress, Problem.t) Result.t

val rebuild : t -> Session_store.Capture.t -> (unit, Problem.t) Result.t

(** Fixed upper vector captured by caller. Continuation is session/sequence;
    concurrent appends outside capture do not change results. Kinds filter event
    kinds explicitly. Response discloses index watermark, omissions and source
    events with no searchable text. [index_complete] describes index coverage,
    independently of [has_more], which describes remaining page candidates.
    [next] is null at EOF or while indexing is incomplete; interrupted rebuilds
    require restarting after indexing. An incomplete empty result is not absence.
    Cold sessions are omitted by default and the result discloses affected
    sessions and event counts. Explicit cold candidates verify text from storage
    and report its unavailability. Search query <=256 bytes; result budget
    4KiB..1MiB, limit 1..100. *)
val search
  :  t
  -> Session_store.Capture.t
  -> text:string
  -> ?session:Session_id.t
  -> ?kinds:string list
  -> ?after:Session.Event_ref.t
  -> ?include_cold:bool
  -> limit:int
  -> max_bytes:int
  -> unit
  -> (Jsonaf.t, Problem.t) Result.t
