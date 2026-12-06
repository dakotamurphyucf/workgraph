(** Per-open-workspace publication of complete search captures. All queue state
    belongs to the service domain. [build] receives only immutable snapshots
    and may execute on a separate domain. *)
type t

val create
  :  sw:Eio.Switch.t
  -> coalesce:(unit -> unit)
  -> build:(previous:State.t -> State.t -> State.t)
  -> State.t
  -> t

(** Replace the pending target after a durable write. At most one build is in
    flight and one successor is pending for this workspace. *)
val publish : t -> State.t -> unit

(** Wait until a complete index covers [through]. A zero lower bound still
    waits for the first build on cold open. Closing wakes all waiters. *)
val await : t -> through:int -> (unit, Problem.t) result

(** Read the latest complete capture covering [through]. After a successful
    [await] this returns immediately, including [Workspace_closed] if the
    generation was closed between calls. *)
val capture : t -> through:int -> (State.t, Problem.t) result

val close : t -> unit
