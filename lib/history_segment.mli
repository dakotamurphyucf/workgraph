(** Bounded, append-only storage for ordered history groups. The caller holds
    exclusive workspace ownership while appending or recovering a segment and
    decides when to rotate. Committed extents never move within a segment. *)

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

(** Device/inode identity of the regular file. Retain the identity across
    appends and captures to detect replacement by an external actor. *)
type identity

(** Stable on-disk ceilings. History remains the default for existing callers.
    Planning may store larger groups with the same checksummed frame encoding. *)
type profile =
  | History
  | Planning

val maximum_group_bytes : int
val maximum_entries : int
val maximum_frame_bytes : int

(** Maximum representable offset. Callers can rotate earlier as needed. *)
val maximum_segment_bytes : int

(** Durably initialize an exclusive empty segment. Activation or rotation must
    durably publish any separate workspace metadata before using the segment. *)
val create : _ Eio.Path.t -> (unit, Problem.t) Result.t

val identify : _ Eio.Path.t -> (identity, Problem.t) Result.t

(** Check the active segment identity and exact end without reading its body. *)
val check_end
  :  ?identity:identity
  -> _ Eio.Path.t
  -> expected_end:int
  -> (unit, Problem.t) Result.t

(** Append one bounded group to a pre-created segment whose size equals
    [expected_end]. Returns immutable entry locations and the new end only
    after one successful file sync. A group includes at least one batch, with
    distinct names per kind. A group that would exceed the segment limit
    reports [Blocked] before writing. On an uncertain write failure recover
    before appending again. The caller serializes writers. *)
val append
  :  ?profile:profile
  -> ?identity:identity
  -> _ Eio.Path.t
  -> expected_end:int
  -> entry list
  -> (location list * int, Problem.t) Result.t

(** Visit verified frames through an exact committed byte boundary. This is
    read-only and can run while a writer grows the same segment after [through].
    The callback must not publish aggregate results if the scan later fails. *)
val scan
  :  ?profile:profile
  -> ?identity:identity
  -> _ Eio.Path.t
  -> through:int
  -> f:((location * string) list -> unit)
  -> (unit, Problem.t) Result.t

(** Visit one verified frame at a time. Truncate a conclusively short final
    frame, and sync the verified prefix before returning its end. A fully
    present but corrupt frame is an error. Apply the result only after success. *)
val recover
  :  ?profile:profile
  -> ?identity:identity
  -> _ Eio.Path.t
  -> f:((location * string) list -> unit)
  -> (int, Problem.t) Result.t

(** Stream chunks from an immutable extent and verify its SHA-256 digest. The
    callback borrows a read-only buffer for the call and receives the offset
    relative to the extent. Use any derived results only after success. *)
val inspect
  :  ?profile:profile
  -> ?identity:identity
  -> _ Eio.Path.t
  -> location
  -> f:(int -> Cstruct.t -> unit)
  -> (unit, Problem.t) Result.t
