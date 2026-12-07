(** Immutable policy for one HTTP listener and one authoritative Unix daemon.
    Credentials are provisioned by hash. An administrator has the full Unix RPC
    surface; a scoped credential uses the same checked grants as the SSH bridge. *)
type t

type credential

(** Load and validate all configuration and scoped profiles before listening.
    Expected configuration errors raise [Json.Decode_error]. Restart the gateway
    to replace the policy. Paths are absolute on the daemon host. *)
val load : fs:_ Eio.Path.t -> string -> t

val socket : t -> string
val authority : t -> string
val bind : t -> string
val port : t -> int

(** The certificate chain and private key in direct TLS mode. [None] is only
    produced for explicitly configured cleartext reverse-proxy backends. *)
val tls : t -> (string * string) option

val valid_token : string -> bool
val authenticate : t -> string -> credential option
val authorize : credential -> Protocol.Request.t -> (unit, Problem.t) result
