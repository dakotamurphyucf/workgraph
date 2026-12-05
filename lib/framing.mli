val max_bytes : int

(** Called after validating the length and before allocating the body. *)
val read_with_reservation : _ Eio.Flow.source -> reserve:(bytes:int -> unit) -> Jsonaf.t

val read : _ Eio.Flow.source -> Jsonaf.t
val write : _ Eio.Flow.sink -> Jsonaf.t -> unit
