open Core

type phase =
  | Queued
  | Completed
  | Failed
[@@deriving equal]

(** The chosen cohort is synced before staging. A resumed job may process only
    these identities and ticket revisions, subject to fresh eligibility checks. *)
type cohort =
  { sessions : Session_id.Set.t
  ; tickets : int Id.Ticket.Map.t
  }

type job =
  { id : string
  ; actor : Id.Actor.t
  ; automatic : bool
  ; phase : phase
  ; cohort : cohort option
  ; result : Jsonaf.t
  }

type t =
  { policy : Retention_policy.t
  ; job : job option
  }

val default : t
val codec : t Api_codec.t
val job_codec : job Api_codec.t
val to_json : t -> Jsonaf.t
val of_json : Jsonaf.t -> t
val job_json : job -> Jsonaf.t
