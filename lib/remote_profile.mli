(** Credential-bound RPC policy loaded from operator-controlled configuration.
    The transport authenticates the caller and chooses its profile. The caller
    must never select a profile by supplying a filesystem path. *)
type t

(** Bounded regular configuration owned by root or the service account and
    writable only by its owner. Parent directories must be operator-controlled. *)
val read_operator_file : max_bytes:int -> fs:_ Eio.Path.t -> string -> string

val load : fs:_ Eio.Path.t -> string -> t
val socket : t -> string
val authority : t -> Remote_authority.t

(** Check method, workspace, actor, recipient and transaction child grants
    before forwarding the request to the private daemon socket. *)
val authorize : t -> Protocol.Request.t -> (unit, Problem.t) result
