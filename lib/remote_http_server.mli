(** Run the bearer-authenticated remote listener described by the absolute
    operator [config] path. Each accepted RPC is authorized before opening its
    private Unix socket exchange with the daemon. The listener retains the
    caller's request ID and returns the daemon's public response envelope.

    End-of-input on an HTTP/1.1 connection releases a parked observation
    early. HTTP/1.0 callers can half-close and continue waiting for the reply.
    An admitted mutation is independent of the waiting HTTP connection.

    The listener and its connections are owned by the calling fiber. Startup
    configuration and network setup failures return a [Problem.t].
    Cancellation and unexpected failures propagate. *)
val run : env:Eio_unix.Stdenv.base -> config:string -> (unit, Problem.t) result
