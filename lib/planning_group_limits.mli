(** Runtime admission limits for grouping planning writes. The byte budgets
    count canonical transaction bytes and the combined canonical transaction
    plus inline object bytes respectively. Binary framing overhead has its own
    bound. A strict singleton retains its independent transaction bound. *)
type t

val create
  :  ?max_members:int
  -> ?max_transaction_bytes:int
  -> ?max_frame_bytes:int
  -> unit
  -> (t, Problem.t) result

val default : t
val max_members : t -> int
val max_transaction_bytes : t -> int
val max_frame_bytes : t -> int

(** Stable format ceilings used to verify persisted frames regardless of runtime
    configuration. The single-transaction limit is shared by strict and grouped
    writes and is independent of the configurable combined budgets. *)
val maximum_members : int

val maximum_transaction_bytes : int
val maximum_frame_bytes : int
val maximum_single_transaction_bytes : int
