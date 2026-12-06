type t

type endpoint =
  | Unix_socket of string
  | Ssh of Ssh_endpoint.t
  | Https of Http_endpoint.t

(** Select a local Unix socket, restricted OpenSSH channel or HTTPS RPC endpoint.
    The same monotonic deadline covers peer verification, connection establishment
    and a single exchange. A transport failure before transmission is definite.
    Overload on a recognized Unix socket may trigger short connection backoff
    before transmitting. Failures after transmission may be uncertain for
    writes. With [sw], an HTTPS client can reuse one connection for sequential
    calls on the switch's domain. The switch owns the connection and closes it
    at scope exit. *)
val connect
  :  ?sw:Eio.Switch.t
  -> env:Eio_unix.Stdenv.base
  -> endpoint
  -> timeout_seconds:float
  -> (t, Problem.t) result

(** One exchange per request with a finite monotonic timeout. No request retry
    or mutation-ID generation. Transport/protocol failures after a write attempt
    report Outcome_unknown for write methods. Socket paths are validated against
    the current native byte bound before connecting. Failure to connect supplies a
    bounded actionable socket diagnostic without an internal exception string.
    External cancellation propagates. *)
val create
  :  net:_ Eio.Net.t
  -> clock:_ Eio.Time.Mono.t
  -> socket:string
  -> timeout_seconds:float
  -> (t, Problem.t) result

(** Initialization profile mismatches remain [Unsupported_version]. Uncertain
    mutation acknowledgements retain [Outcome_unknown]; no automatic retries. *)
val execute : t -> Protocol.Request.t -> (Protocol.response, Problem.t) result

(** Returns the complete validated public [{data; meta}] result. Per-method data
    contracts are enforced by typed helpers; generic callers inspect metadata. *)
val invoke : t -> Protocol.Request.t -> (Jsonaf.t, Problem.t) result

module Commit = Mutation_acknowledgement.Commit

(** Encodes and validates every public domain command. The caller owns the stable
    mutation ID. A strictly acknowledged standalone empty claim-next is an
    [Observed_empty] capture and may be reevaluated with identical bytes. All
    selected allocations and other mutations require [Committed] publication.
    Transport loss and malformed acknowledgements retain [Outcome_unknown]. *)
val mutate
  :  t
  -> ?run:Id.Run.t
  -> workspace:Id.Workspace.t
  -> actor:Id.Actor.t
  -> mutation_id:Id.Mutation.t
  -> Domain_command.t
  -> (Mutation_acknowledgement.t, Problem.t) result

module Administration : sig
  type t =
    | Create of
        { workspace : Id.Workspace.t
        ; name : string
        ; root : string
        }
    | Register of { root : string }
    | Open of Id.Workspace.t
    | Close of Id.Workspace.t
    | Unregister of Id.Workspace.t
    | Export of
        { workspace : Id.Workspace.t
        ; destination : string
        }
    | Export_all of
        { destination : string
        ; allow_partial : bool
        }
    | Cancel_export of { job_id : string }
    | Retry_export of { job_id : string }
    | Restore of
        { directory : string
        ; root : string
        }
    | Restore_all of
        { directory : string
        ; roots : (Id.Workspace.t * string) list
        }
    | Cancel_restore of
        { target_actor : Id.Actor.t
        ; target_mutation : Id.Mutation.t
        }
end

(** Returns the original public receipt envelope. [Ok] requires explicit durable
    publication; a missing/false acknowledgement reports [Outcome_unknown]. *)
val administrate
  :  t
  -> actor:Id.Actor.t
  -> mutation_id:Id.Mutation.t
  -> Administration.t
  -> (Jsonaf.t, Problem.t) result

module Query_result : sig
  type t =
    { workspace_revision : Api_position.Workspace_revision.t
    ; data : Jsonaf.t
    ; budget : Jsonaf.t
    }
end

val query
  :  t
  -> workspace:Id.Workspace.t
  -> parameters:(string * Jsonaf.t) list
  -> Query_request.t
  -> (Query_result.t, Problem.t) result
