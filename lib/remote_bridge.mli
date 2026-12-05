(** Serve a single Workgraph request over stdin/stdout. OpenSSH must force this
    command with a trusted absolute profile path tied to the authenticated
    credential. The bridge checks the requested authority, workspace, actor,
    and method scope before forwarding to the configured Unix socket.
    A valid reply uses the existing protocol envelope. *)
val run : env:Eio_unix.Stdenv.base -> profile:string -> (unit, Problem.t) result
