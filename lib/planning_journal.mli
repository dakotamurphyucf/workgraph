type t

val segment_name : string

(** Recover the verified suffix after the exact loose base HEAD. The callback
    receives one verified frame at a time and only publishes after success. *)
val recover
  :  root:_ Eio.Path.t
  -> workspace:Id.Workspace.t
  -> base_head:string
  -> f:((History_segment.location * string) list -> unit)
  -> (t option, Problem.t) Result.t

val activate
  :  root:_ Eio.Path.t
  -> workspace:Id.Workspace.t
  -> base_head:string
  -> (t, Problem.t) Result.t

val check : t -> root:_ Eio.Path.t -> (unit, Problem.t) Result.t

(** Append one whole frame and return its immutable locations after file sync. *)
val append
  :  t
  -> root:_ Eio.Path.t
  -> History_segment.entry list
  -> (t * History_segment.location list, Problem.t) Result.t
