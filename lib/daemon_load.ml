open Core

type t =
  { connections : int
  ; parked_observers : int
  ; reserved_frame_bytes : int
  ; queued_operations : int
  ; oldest_queue_ms : int
  ; executing : int
  ; accepted_connections : int
  ; refused_requests : int
  }

let codec =
  let open Api_codec.Fields in
  let field name = required name (Api_codec.decimal ~max:Int.max_value) in
  both
    (both
       (both (field "connections") (field "parked_observers"))
       (both (field "reserved_frame_bytes") (field "queued_operations")))
    (both
       (both (field "oldest_queue_ms") (field "executing"))
       (both (field "accepted_connections") (field "refused_requests")))
  |> map
       ~decode:
         (fun
           ( ((connections, parked_observers), (reserved_frame_bytes, queued_operations))
           , ((oldest_queue_ms, executing), (accepted_connections, refused_requests)) ) ->
         { connections
         ; parked_observers
         ; reserved_frame_bytes
         ; queued_operations
         ; oldest_queue_ms
         ; executing
         ; accepted_connections
         ; refused_requests
         })
       ~encode:(fun t ->
         ( ( (t.connections, t.parked_observers)
           , (t.reserved_frame_bytes, t.queued_operations) )
         , ((t.oldest_queue_ms, t.executing), (t.accepted_connections, t.refused_requests))
         ))
  |> Api_codec.object_
;;
