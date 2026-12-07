(** An HTTPS RPC URL and an optional client-local bearer token path. *)
type t

(** Require [https://HOST[:port]/rpc/AUTHORITY]. Accept DNS names, IPv4 and
    bracketed IPv6; reject user information, query strings, and fragments.
    A supplied token file must be an absolute path. This function performs no I/O. *)
val of_string : ?token_file:string -> string -> (t, Problem.t) result

val to_string : t -> string
val token_file : t -> string option

type connection

(** Install the operating system entropy generator if the process has no
    generator configured. Safe to call from multiple domains. *)
val initialize_tls_rng : unit -> unit

(** Load a bearer token from the configured token file, falling back to
    [WORKGRAPH_TOKEN_FILE]. The path must be absolute and name a regular file
    with no group or other permission bits. Load platform trust anchors,
    honoring [SSL_CERT_FILE]. Preparation performs no network I/O. An optional
    switch owns at most one reusable TLS connection. Use the resulting client
    on that switch's domain. *)
val prepare
  :  t
  -> ?sw:Eio.Switch.t
  -> env:Eio_unix.Stdenv.base
  -> unit
  -> (connection, Problem.t) result

(** Establish an authenticated TLS connection and send one canonical JSON POST.
    No application data is sent before TLS authentication. [on_attempt] runs
    immediately before the first HTTP write. Follow no redirects and perform no
    request retries. Accept a bounded complete HTTP 200 JSON body, framed by
    Content-Length or chunked transfer coding. The caller supplies the exchange
    deadline and handles uncertainty when the connection fails after
    [on_attempt]. Use [sw] for an unscoped connection. A scoped connection may
    be reused after [decode] accepts a complete response. *)
val exchange
  :  connection
  -> sw:Eio.Switch.t
  -> Jsonaf.t
  -> on_attempt:(unit -> unit)
  -> decode:(Jsonaf.t -> 'a)
  -> 'a
