open Core

type status =
  | Disabled
  | Missing_destination
  | Destination_unavailable
  | Below_watermark
  | Insufficient_space
  | No_eligible
  | Ready
[@@deriving equal]

type t

(** Select oldest eligible archived sessions first, then terminal tickets.
    [forced] bypasses watermarks while preserving policy, pin, budget and
    filesystem checks. The observations are advisory and never reserve disk.
    Planning, history and ticket observations must describe the same workspace
    capture. A resumed job restricts selection to its original cohort before applying
    item and byte budgets. Per-family candidate counts also remain available when disabled. *)
val create
  :  ?cohort:Retention_control.cohort
  -> Retention_policy.t
  -> forced:bool
  -> pressure:Retention_policy.pressure
  -> now_unix_ms:int64
  -> state:State.t
  -> history:Session_store.Capture.t
  -> tickets:Ticket_retention.Candidate.t list
  -> source_space:Platform.Filesystem_space.t option
  -> destination_space:Platform.Filesystem_space.t option
  -> t

val status : t -> status
val sessions : t -> Session_id.Set.t
val tickets : t -> Ticket_retention.Candidate.t list
val history_estimate : t -> Session_store.Cold.estimate
val ticket_archive_bytes : t -> int

(** Run after staged history copying, when the source has already incurred copy
    costs. These checks ignore new staging estimates and watermarks. *)
val eligible_sessions : t -> Session_id.Set.t

val eligible_tickets : t -> Id.Ticket.Set.t
val reserve_available : t -> bool
val to_json : t -> Jsonaf.t
