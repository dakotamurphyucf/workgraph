open Core

type t =
  { mutable current : State.t
  ; mutable target : State.t
  ; mutable ready : bool
  ; mutable running : bool
  ; mutable closed : bool
  ; changed : Eio.Condition.t
  ; sw : Eio.Switch.t
  ; coalesce : unit -> unit
  ; build : previous:State.t -> State.t -> State.t
  }

let rec advance t =
  t.coalesce ();
  if not t.closed
  then (
    let target = t.target in
    let indexed = t.build ~previous:t.current target in
    if not t.closed
    then (
      t.current <- indexed;
      t.ready <- true;
      Eio.Condition.broadcast t.changed;
      if State.revision t.target > State.revision indexed then advance t))
;;

let publish t target =
  t.target <- target;
  if (not t.running) && (not t.closed) && State.revision target > State.revision t.current
  then (
    t.running <- true;
    Eio.Fiber.fork_daemon ~sw:t.sw (fun () ->
      Exn.protect ~finally:(fun () -> t.running <- false) ~f:(fun () -> advance t);
      `Stop_daemon))
;;

let create ~sw ~coalesce ~build target =
  let current = State.search_index_base target in
  let t =
    { current
    ; target
    ; ready = State.revision current = State.revision target
    ; running = false
    ; closed = false
    ; changed = Eio.Condition.create ()
    ; sw
    ; coalesce
    ; build
    }
  in
  publish t target;
  t
;;

let rec capture t ~through =
  if t.closed
  then Error (Problem.create Workspace_closed "workspace closed during search")
  else if t.ready && State.revision t.current >= through
  then Ok t.current
  else (
    Eio.Condition.await_no_mutex t.changed;
    capture t ~through)
;;

let await t ~through = Result.map (capture t ~through) ~f:ignore

let close t =
  t.closed <- true;
  Eio.Condition.broadcast t.changed
;;
