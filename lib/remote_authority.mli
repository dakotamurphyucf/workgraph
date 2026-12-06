(** Stable operator-assigned identity for an authoritative daemon registry.
    Pair this identity with authenticated peer verification for remote retries. *)
type t

val of_string : string -> (t, Problem.t) result
val to_string : t -> string
