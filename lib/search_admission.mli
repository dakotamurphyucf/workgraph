(** Planning-search admission owned by one Eio domain. Pending workspaces
    take turns, with FIFO service inside each workspace. Cancellation releases
    the reservation even if it races a grant. *)
type t

val create : capacity:int -> t
val with_slot : t -> workspace:string -> f:(unit -> 'a) -> 'a
