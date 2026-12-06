open Core

(** Explicit agent-local defaults. No current ticket or process-global actor.
    Paths must be absolute; identities are validated on decoding. Actor/run may
    both be omitted for observer defaults. A run requires an actor; this is
    convenience, never authorization or a security boundary. An HTTPS context
    selects its [url] and may specify [token_file], a path to a private
    credential file. *)
type t

val of_json : Jsonaf.t -> (t, Problem.t) Result.t
val to_json : t -> Jsonaf.t
val endpoint : t -> Client.endpoint

(** Access a local context's socket. Remote contexts raise
    [Json.Decode_error Invalid_argument]; use [endpoint] for any transport. *)
val socket : t -> string

val request_directory : t -> string option

(** Inserts missing scope/attribution defaults admitted by executable schemas.
    Ordinary read methods receive only the workspace default: actor/run query
    filters and target identities remain explicit. [transaction.preflight] receives
    the intended writer actor/run defaults, matching [transaction.apply] without
    performing a write. [upload.status] receives its required owner actor default;
    [upload.list] receives only the workspace default and lists all staging owners.
    Write methods receive applicable actor/run defaults,
    including actor-owned upload staging. Local upload/download helpers
    have explicit scope rules; unknown methods receive no defaults. Explicit fields
    always win. Observer defaults reject a missing write actor before journaling
    via [Json.Decode_error Invalid_argument]; an explicit actor enables writes. *)
val apply
  :  t
  -> method_:string
  -> fields:(string * Jsonaf.t) list
  -> (string * Jsonaf.t) list

(** Explicit CLI [--self] expansion only. For inbox.read/wait/ack and
    request.list/acknowledge/accept, supply a missing actor [recipient]. For
    run.get/transition/observe/link_session and reservation.acquire/paths.acquire
    (including local reservation wait helpers), supply missing [target_run_id].
    This selects ownership separately from the invocation's [run_id] attribution;
    normal daemon attribution checks still apply to the expanded fields.
    Explicit selectors win, even without context. Missing required actor/run
    context and unsupported methods return actionable Invalid_argument. This
    operation never defaults general reads, reassign destinations or API params
    named [self]; raw JSON fields remain subject to normal schema validation. *)
val apply_self
  :  t option
  -> method_:string
  -> fields:(string * Jsonaf.t) list
  -> ((string * Jsonaf.t) list, Problem.t) Result.t

(** Reading uses Eio and a bounded regular-file contract. Invalid input paths are
    Invalid_argument; other expected local I/O failures are Local_io. *)
val load : fs:_ Eio.Path.t -> string -> (t, Problem.t) Result.t

(** Publish complete synchronized bytes atomically without replacing an existing
    context. Readers never observe a partly written published file. A random
    private sibling stages the bytes; invalid input paths are Invalid_argument and
    other expected local I/O failures are Local_io. Cancellation and unexpected
    errors propagate. *)
val save
  :  t
  -> fs:_ Eio.Path.t
  -> random:_ Eio.Flow.source
  -> string
  -> (unit, Problem.t) Result.t
