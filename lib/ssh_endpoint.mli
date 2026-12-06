(** An OpenSSH host alias and a stable identity for one Workgraph authority.
    The optional config file is a client-local absolute path. *)
type t

val of_string : ?config:string -> string -> (t, Problem.t) result
val to_string : t -> string
val config : t -> string option
val arguments : t -> string list
val greeting : t -> Jsonaf.t

module Authority : sig
  type t = Remote_authority.t

  val of_string : string -> (t, Problem.t) result
  val command : t -> string
  val greeting : t -> Jsonaf.t
end
