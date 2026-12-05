(** Point-in-time main-domain admission counters. Queued operations include
    observers currently submitting a read. Their idle wait is excluded.
    Executing counts dispatcher RPCs, not background worker jobs. *)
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

val codec : t Api_codec.t
