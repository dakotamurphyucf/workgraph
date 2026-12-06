open Core

type waiter =
  { wake : unit Eio.Promise.u
  ; mutable granted : bool
  }

type workspace_queue =
  { waiters : waiter Doubly_linked.t
  ; mutable turn : string Doubly_linked.Elt.t
  }

type t =
  { mutable available : int
  ; turns : string Doubly_linked.t
  ; queues : workspace_queue String.Table.t
  }

let create ~capacity =
  if capacity < 1 then invalid_arg "search capacity must be positive";
  { available = capacity
  ; turns = Doubly_linked.create ()
  ; queues = String.Table.create ()
  }
;;

let release t =
  match Doubly_linked.remove_first t.turns with
  | None -> t.available <- t.available + 1
  | Some workspace ->
    let queue = Hashtbl.find_exn t.queues workspace in
    let waiter = Option.value_exn (Doubly_linked.remove_first queue.waiters) in
    if Doubly_linked.is_empty queue.waiters
    then Hashtbl.remove t.queues workspace
    else queue.turn <- Doubly_linked.insert_last t.turns workspace;
    waiter.granted <- true;
    Eio.Promise.resolve waiter.wake ()
;;

let acquire t workspace =
  if t.available > 0
  then t.available <- t.available - 1
  else (
    let queue =
      Hashtbl.find_or_add t.queues workspace ~default:(fun () ->
        { waiters = Doubly_linked.create ()
        ; turn = Doubly_linked.insert_last t.turns workspace
        })
    in
    let ready, wake = Eio.Promise.create () in
    let waiter = { wake; granted = false } in
    let entry = Doubly_linked.insert_last queue.waiters waiter in
    match Eio.Promise.await ready with
    | () -> ()
    | exception exn ->
      let backtrace = Stdlib.Printexc.get_raw_backtrace () in
      if waiter.granted
      then release t
      else (
        Doubly_linked.remove queue.waiters entry;
        if Doubly_linked.is_empty queue.waiters
        then (
          Doubly_linked.remove t.turns queue.turn;
          Hashtbl.remove t.queues workspace));
      Stdlib.Printexc.raise_with_backtrace exn backtrace)
;;

let with_slot t ~workspace ~f =
  acquire t workspace;
  Exn.protect ~finally:(fun () -> release t) ~f
;;
