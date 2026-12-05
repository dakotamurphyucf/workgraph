open Core
module Status = Agent_run_event.Status
module Parent_stop_policy = Agent_run_event.Parent_stop_policy
module Runner_action = Agent_run_event.Runner_action
module Record = Agent_run_event.Record
module Change = Agent_run_event
module Command = Agent_run_command

type t
type prepared

val empty : t

(** Immutable advisory inventory, including inactive keys retained for revision
    fencing; never ownership or fairness state. *)
val contention : t -> Reservation_contention.t

val revision : t -> int

(** This subsystem enforces run/attempt lifecycle, ownership and capabilities.
    Full Workgraph admission is enforced by Planning preparation and replay,
    which compose ticket claims with attempts. Pool slots are not inferred from
    attempts alone here; callers must use the Planning facade for acquisitions. *)
val prepare
  :  t
  -> ?now_unix_ms:int64
  -> Command.t
  -> actor:Id.Actor.t
  -> run:Id.Run.t option
  -> timestamp:string
  -> sequence:int
  -> (prepared, Problem.t) Result.t

val candidate : prepared -> t
val changes : prepared -> Change.t list

(** Run mutations return the bounded resulting [Run_receipt] snapshot. Pool and
    ticket-policy mutations return their actual identity, affected entity's
    [revision] and resulting policy fields. Durable retries retain the original
    snapshot even after later writes; observation is caller-reported metadata.
    Attempt mutations return [attempt_id], entity [revision] and current [state].
    Ticket path policy mutations likewise return their own guarded revision.
    Aggregate reservation/action/condition/recovery mutations explicitly return
    [coordination_revision]; nested condition/signal/recovery receipts retain
    their independent identities and counters. Workspace revision is supplied
    separately by the enclosing durable response metadata. *)
val result : prepared -> Jsonaf.t

(** Replay checks counters, immutable provenance, lifecycle and reservation
    fencing. Input state remains immutable on every error. *)
val apply : t -> Change.t -> (t, Problem.t) Result.t

val validate_references
  :  t
  -> ticket_exists:(Id.Ticket.t -> bool)
  -> session_exists:(Session_id.t -> bool)
  -> resource_version_exists:(Id.Resource.t -> revision:int -> bool)
  -> handoff_exists:(Id.Ticket.t -> revision:int -> bool)
  -> (unit, Problem.t) Result.t

(** Check changed records of a successor. [previous] must have passed the full
    reference check. The predicates must continue to accept every reference
    accepted for [previous]. *)
val validate_reference_successor
  :  t
  -> previous:t
  -> ticket_exists:(Id.Ticket.t -> bool)
  -> session_exists:(Session_id.t -> bool)
  -> resource_version_exists:(Id.Resource.t -> revision:int -> bool)
  -> handoff_exists:(Id.Ticket.t -> revision:int -> bool)
  -> (unit, Problem.t) Result.t

val validate_attempt_owner
  :  t
  -> Attempt.Id.t
  -> actor:Id.Actor.t
  -> run:Id.Run.t
  -> ticket:Id.Ticket.t
  -> token:int
  -> (unit, Problem.t) Result.t

val validate_reservation_owner
  :  t
  -> ?now_unix_ms:int64
  -> Reservation.Name.t
  -> run:Id.Run.t
  -> token:int
  -> (unit, Problem.t) Result.t

val get_run : t -> Id.Run.t -> Record.t option
val get_attempt : t -> Attempt.Id.t -> Attempt.t option
val get_reservation : t -> Reservation.Name.t -> Reservation.t option

(** Attempts in ascending attempt ID order, including terminal attempts. *)
val attempts_for_ticket : t -> Id.Ticket.t -> Attempt.t list

(** Nonterminal attempts grouped by ticket in this immutable snapshot. Each
    group retains [attempts_for_ticket] order. Tickets with no active attempts
    are absent. *)
val active_attempts_by_ticket : t -> Attempt.t list Id.Ticket.Map.t

(** Every previously registered nonterminal run retains its actor and remains
    nonterminal. An existing run removal or actor change requires a full check. *)
val preserves_active_owner_runs : t -> previous:t -> bool

val pending_actions : t -> Runner_action.t list

(** Distinct session references retained by run or attempt provenance, in
    ascending session ID order. *)
val session_references : t -> Session_id.t list

module Liveness : sig
  type t =
    | Unobserved
    | Fresh
    | Stale
  [@@deriving sexp, equal]
end

(** Derived liveness does not change status, observations or ownership. Missing
    observations are [Unobserved]. Times count UTC milliseconds; an observed
    backwards clock reports [Stale] conservatively. *)
val liveness : Record.t -> now_unix_ms:int64 -> after_ms:int64 -> Liveness.t

(** True only for [Stale] observed liveness; unobserved runs are not stale. *)
val stale : Record.t -> now_unix_ms:int64 -> after_ms:int64 -> bool

val decode : method_:string -> params:Jsonaf.t -> (Command.t, Problem.t) Result.t
val encode : Command.t -> string * Jsonaf.t
val query : t -> method_:string -> params:Jsonaf.t -> (Jsonaf.t, Problem.t) Result.t
val mutation_methods : string list
val query_methods : string list
val to_json : t -> Jsonaf.t
val get_ticket_policy : t -> Id.Ticket.t -> Allocation.Ticket_policy.t option

(** Pool admission belongs to Planning's composition of claims and attempts.
    [allocated_tickets] must be the immutable union of claimed tickets and live
    attempts, deduplicated by ticket. A ticket consumes one unit in each pool.
    The snapshot is caller-supplied data, not authorization to omit occupancy.
    Run/attempt ownership and capability invariants remain enforced here. *)
val allocation_candidate
  :  t
  -> allocated_tickets:Id.Ticket.Set.t
  -> ticket:Id.Ticket.t
  -> priority:int
  -> creation_sequence:int
  -> ready:bool
  -> available:bool
  -> Allocation.Candidate.t

val attempts_for_run : t -> Id.Run.t -> Attempt.t list
val runs : t -> Record.t list
val attempts : t -> Attempt.t list
val reservations : t -> Reservation.t list
val pools : t -> Allocation.Definition.t list
val has_pools : t -> bool
val ticket_policies : t -> Allocation.Ticket_policy.t list

module Start_blocker : sig
  type t =
    | Run_required of Path_scope.t
    | Path_conflict of
        { target : Path_scope.t
        ; reservation : Path_scope.t
        ; holder : Reservation.Holder.t
        }
    | Expired_required_ownership of
        { target : Path_scope.t
        ; reservation : Path_scope.t
        ; holder : Reservation.Holder.t
        }
    | Ownership_mode of
        { target : Path_scope.t
        ; holder : Reservation.Holder.t
        }
    | External_condition of External_condition.Blocker.t
  [@@deriving sexp, equal]

  val to_json : t -> Jsonaf.t
end

(** Required paths and current unsatisfied external declarations gate readiness.
    Expiry never releases ownership. No run gives an actionable path blocker.
    Live compatible covering holds are reused; upgrades are never implicit. *)
val start_blockers
  :  t
  -> ticket:Id.Ticket.t
  -> run:Id.Run.t option
  -> now_unix_ms:int64
  -> Start_blocker.t list

(** Bounded token-free conflicting path owners for a claim's requirements. *)
val start_conflict : t -> ticket:Id.Ticket.t -> run:Id.Run.t option -> Problem.t option

(** Immutable preparation of all missing required paths. The lifecycle stages
    these changes with claim/attempt changes in one serialized durable commit.
    New automatic holds are indefinite. Compatible existing Manual holds are
    reused without adoption; Automatic holds record the exact claim borrower.
    [previous_claim] is removed before reassignment acquisition, atomically.
    Direct attempt finish retains the borrower while the ticket claim remains.
    [actor]/[run] attribute the invoking transaction; destination ownership is
    [claim.actor]/[claim.run], which may differ during administrative reassignment.
    Full admission and exact claim-transition authority belong to Planning
    composition and replay, not this lower-level holder preparation helper. *)
val prepare_start_reservations
  :  t
  -> claim:Reservation.Claim.t
  -> previous_claim:Reservation.Claim.t option
  -> actor:Id.Actor.t
  -> run:Id.Run.t option
  -> timestamp:string
  -> sequence:int
  -> now_unix_ms:int64
  -> (prepared, Problem.t) Result.t

(** Pure exact cleanup computation. Preserves Manual holds and sibling borrowers;
    increments coordination revision once iff ownership changes. This lower-level
    primitive is not public command authority: Planning requires the logged
    transition below followed by the exact permitted claim exit/recovery. *)
val release_claim_reservations : t -> Reservation.Claim.t -> (t, Problem.t) Result.t

(** Logged exact cleanup; Planning couples this internal event to the next
    permitted claim exit/recovery. No public standalone release command exists. *)
val prepare_release_claim_reservations
  :  t
  -> claim:Reservation.Claim.t
  -> actor:Id.Actor.t
  -> run:Id.Run.t option
  -> timestamp:string
  -> sequence:int
  -> (prepared, Problem.t) Result.t

val validate_claim_borrowers
  :  t
  -> claim_exists:(Reservation.Claim.t -> bool)
  -> (unit, Problem.t) Result.t

val get_path_reservation : t -> Path_scope.t -> Path_reservation.t option
val get_ticket_paths : t -> Id.Ticket.t -> Ticket_paths.t option
val path_reservations : t -> Path_reservation.t list
val ticket_paths : t -> Ticket_paths.t list
val external_conditions : t -> External_condition.t
val get_recovery : t -> Coordination_id.Recovery.t -> Ownership_recovery.t option
val recoveries : t -> Ownership_recovery.t list

(** Validate historical declaration/signal/recovery pins against the final staged
    immutable capture, after all transaction operations have applied. *)
val validate_coordination_references
  :  t
  -> ticket_exists:(Id.Ticket.t -> bool)
  -> pin_exists:(Evidence_event.Pin.t -> bool)
  -> (unit, Problem.t) Result.t

val event_references : t -> Session.Event_ref.t list

(** Most recently started attempt under the exact ticket claim token, including
    terminal attempts. Ordering is its immutable coordination creation revision;
    later updates and identifier spelling do not reorder attempts. *)
val latest_attempt_for_ticket : t -> ticket:Id.Ticket.t -> token:int -> Attempt.t option

(** Paths whose existing timed ownership needs an explicit observation clock. *)
val start_clock_required
  :  t
  -> ticket:Id.Ticket.t
  -> run:Id.Run.t option
  -> Path_scope.t list

(** Called only inside an enclosing guarded durable ticket-recovery transition.
    Rechecks each active attempt's exact ticket/token/run and registered actor,
    then cancels it with the recovery reason. Preserves terminal history and never
    changes replacement ownership. The enclosing audit is the durable event. *)
val cancel_recovered_attempts
  :  t
  -> Ticket_lifecycle.Recovery.t
  -> (t, Problem.t) Result.t
