open Core

module Workspace_actor = struct
  module T = struct
    type t = string option * string [@@deriving compare, sexp_of]
  end

  include T
  include Comparator.Make (T)
end

let connection_limit = 1280
let observer_limit = 1024
let frame_limit = 64 * 1024 * 1024
let observer_byte_limit = frame_limit / 4

type queued = int

type t =
  { mutable connections : int
  ; mutable accepted : int
  ; mutable refused : int
  ; mutable bytes : int
  ; mutable observer_bytes : int
  ; mutable observers : int
  ; mutable executing : int
  ; mutable serial : int
  ; mutable queue : Mtime.t Int.Map.t
  ; mutable actors : (Workspace_actor.t, int, Workspace_actor.comparator_witness) Map.t
  ; mutable workspaces : int String.Map.t
  ; released : Eio.Condition.t
  ; polls : Eio.Semaphore.t
  }

let create () =
  { connections = 0
  ; accepted = 0
  ; refused = 0
  ; bytes = 0
  ; observer_bytes = 0
  ; observers = 0
  ; executing = 0
  ; serial = 0
  ; queue = Int.Map.empty
  ; actors = Map.empty (module Workspace_actor)
  ; workspaces = String.Map.empty
  ; released = Eio.Condition.create ()
  ; polls = Eio.Semaphore.make 16
  }
;;

let with_connection t ~f =
  t.connections <- t.connections + 1;
  t.accepted <- t.accepted + 1;
  Exn.protect ~finally:(fun () -> t.connections <- t.connections - 1) ~f
;;

let reserve_frame t ~bytes =
  Eio.Condition.loop_no_mutex t.released (fun () ->
    if t.bytes + bytes > frame_limit
    then None
    else (
      t.bytes <- t.bytes + bytes;
      Some ()))
;;

let release_frame t ~bytes =
  t.bytes <- t.bytes - bytes;
  Eio.Condition.broadcast t.released
;;

let count counts =
  Option.value_map ~default:0 ~f:(fun id -> Option.value (Map.find counts id) ~default:0)
;;

let adjust counts key delta =
  Option.value_map key ~default:counts ~f:(fun key ->
    Map.change counts key ~f:(fun previous ->
      let next = Option.value previous ~default:0 + delta in
      if next = 0 then None else Some next))
;;

let with_request t ~observer ~bytes ~workspace ~actor ~f =
  let actor = Option.map actor ~f:(fun actor -> workspace, actor) in
  let refuse message =
    t.refused <- t.refused + 1;
    Error (Problem.create Blocked ("request not admitted: " ^ message))
  in
  if
    observer
    && (t.observers >= observer_limit || t.observer_bytes + bytes > observer_byte_limit)
  then refuse "observer capacity is full; retry after an existing wait ends"
  else if (not observer) && count t.workspaces workspace >= 1024
  then refuse "workspace has 1024 outstanding operations"
  else if (not observer) && count t.actors actor >= 64
  then refuse "actor has 64 outstanding operations"
  else (
    let adjust_usage delta =
      if observer
      then (
        t.observers <- t.observers + delta;
        t.observer_bytes <- t.observer_bytes + (delta * bytes))
      else (
        t.workspaces <- adjust t.workspaces workspace delta;
        t.actors <- adjust t.actors actor delta)
    in
    adjust_usage 1;
    Exn.protect ~finally:(fun () -> adjust_usage (-1)) ~f)
;;

let poll t ~f =
  Eio.Semaphore.acquire t.polls;
  Exn.protect ~finally:(fun () -> Eio.Semaphore.release t.polls) ~f
;;

let enqueue t ~now =
  t.serial <- t.serial + 1;
  t.queue <- Map.set t.queue ~key:t.serial ~data:now;
  t.serial
;;

let dequeue t id = t.queue <- Map.remove t.queue id

let with_dispatch t ~f =
  t.executing <- t.executing + 1;
  Exn.protect ~finally:(fun () -> t.executing <- t.executing - 1) ~f
;;

let snapshot t ~now =
  let oldest_queue_ms =
    Option.value_map (Map.min_elt t.queue) ~default:0 ~f:(fun (_, began) ->
      Float.to_int (Mtime.Span.to_float_ns (Mtime.span began now) /. 1e6))
  in
  { Daemon_load.connections = t.connections
  ; parked_observers = t.observers
  ; reserved_frame_bytes = t.bytes
  ; queued_operations = Map.length t.queue
  ; oldest_queue_ms
  ; executing = t.executing
  ; accepted_connections = t.accepted
  ; refused_requests = t.refused
  }
;;
