open Core

type durability =
  | Durable
  | Buffered

type t =
  | Create of Session.t
  | Archive of Session_id.t
  | Append of
      { session : Session_id.t
      ; inputs : Session_event.Input.t list
      ; durability : durability
      }

(** Decode through the same public codecs used by method descriptors. Resolved
    references never admit planning aliases. Scope/version existence checks remain
    the enclosing dispatcher's responsibility. [durability] is the policy selected at
    daemon startup. The service always supplies nonnegative
    [now_unix_ms] for server creation time; omission permits library fixtures. *)
val decode
  :  workspace:Id.Workspace.t
  -> actor:Id.Actor.t
  -> ?run:Id.Run.t
  -> durability:durability
  -> ?now_unix_ms:int64
  -> method_:string
  -> params:Jsonaf.t
  -> unit
  -> (t, Problem.t) Result.t

val session_scopes : t -> Entity_ref.t list
val resource_versions : t -> Session_event.Resource_ref.t list

(** Publish on the separate durable journal, or prepare a buffered append using
    [available_buffered_bytes], then project and validate the receipt. Pending
    acceptance does not expose event references. Invalid internal
    response data raises [Api_method.Invalid_response], preserving uncertain-write
    behavior; cancellation and unexpected exceptions propagate. *)
val execute
  :  Session_store.t
  -> t
  -> actor:Id.Actor.t
  -> ?run:Id.Run.t
  -> ?now_unix_ms:int64
  -> ?available_buffered_bytes:int
  -> ?validate_buffered_owner:(unit -> unit)
  -> ?on_before_publish:(Session_store.Capture.t -> unit)
  -> key:string
  -> request_hash:string
  -> unit
  -> (Jsonaf.t, Problem.t) Result.t

(** Execute typed queries against this fixed capture. Budgets fit complete public
    metadata records and exact byte prefixes with explicit cursors; oversized
    captures/records return [Blocked]. [history.payloads] reserves metadata for all
    1..100 ordered references, then fills primary payload prefixes in request order.
    Every item appears, including a zero-byte prefix with [has_more=true] when the
    budget is spent; continue that item through [history.payload] at [next_offset]
    with the returned capture head. Missing references fail the entire query.
    The internal response includes [capture],
    projected by [Api_response.History] into public [meta.history_capture]. *)
val query
  :  Session_store.Capture.t
  -> fs:_ Eio.Path.t
  -> root:string
  -> index:History_index.t
  -> method_:string
  -> params:Jsonaf.t
  -> (Jsonaf.t, Problem.t) Result.t

val mutation_methods : string list
val query_methods : string list
