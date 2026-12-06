open Core

(** Operator policy for one workspace. Destination is an absolute directory.
    Explicit pins persist independently of the current contents of a workspace. *)
type t = private
  { enabled : bool
  ; destination : string option
  ; high_percent : int
  ; low_percent : int
  ; min_age_days : int
  ; max_items : int
  ; max_bytes : int
  ; reserve_bytes : int64
  ; pinned_sessions : Session_id.Set.t
  ; pinned_tickets : Id.Ticket.Set.t
  }

val default : t
val codec : t Api_codec.t
val with_destination : t -> string option -> (t, Problem.t) Result.t
val cutoff_unix_ms : t -> now_unix_ms:int64 -> int64

type pressure =
  { history : bool
  ; tickets : bool
  }

(** Eligible meter families use the high watermark to start and the low
    watermark to keep running. A watermark is a percentage of configured quota. *)
val pressure : t -> was_active:bool -> Admission.t list -> pressure
