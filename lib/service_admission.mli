open Core

(** Owned by fibers on the service domain. Reservations never cross into the disk
    or history domains. All byte counts measure the announced wire body and do
    not estimate OCaml heap size. *)
type t

val create : unit -> t
val connection_limit : int
val with_connection : t -> f:(unit -> 'a) -> 'a

(** Reserve bytes before allocating or parsing a frame. The caller owns the
    reservation through response or cancellation and must release it once. *)
val reserve_frame : t -> bytes:int -> unit

val release_frame : t -> bytes:int -> unit

(** Limit parked observers separately and retain ordinary connection/byte
    capacity. Charge non-observer requests by workspace and supplied actor
    until completion. Refusal happens before dispatch. *)
val with_request
  :  t
  -> observer:bool
  -> bytes:int
  -> workspace:string option
  -> actor:string option
  -> f:(unit -> ('a, Problem.t) Result.t)
  -> ('a, Problem.t) Result.t

(** Polls share a small FIFO lane so a broadcast cannot enqueue a thousand
    reads ahead of a writer. Parked time does not hold a poll permit. *)
val poll : t -> f:(unit -> 'a) -> 'a

type queued

val enqueue : t -> now:Mtime.t -> queued
val dequeue : t -> queued -> unit
val snapshot : t -> now:Mtime.t -> Daemon_load.t
val with_dispatch : t -> f:(unit -> 'a) -> 'a
