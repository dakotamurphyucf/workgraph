open Core

(** Private pure application of resolved changes. Individual applications may
    yield a staged graph; only replay validates a whole transaction, binds its
    attribution/evidence and creates its audit entry. Invariant failures in
    apply_event raise Json.Decode_error. replay returns expected failures. *)
val apply_event : Planning_state.t -> Planning_state.Event.t -> Planning_state.t

val replay
  :  ?defer_search_index:bool
  -> ?admit:bool
  -> Planning_state.t
  -> Jsonaf.t
  -> (Planning_state.t, Problem.t) Result.t

(** Apply an already decoded storage event envelope. Domain transition and
    successor validation still run, including for intermediate commits. The
    service may defer the lexical index and reconcile it from an indexed capture
    before serving metadata searches. *)
val replay_validated
  :  ?defer_search_index:bool
  -> Planning_state.t
  -> Storage_event.t
  -> (Planning_state.t, Problem.t) Result.t
