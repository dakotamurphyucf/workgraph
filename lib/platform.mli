(** Narrow POSIX adapter: Eio owns every descriptor; blocking system calls run
    in Eio system threads. No ordinary file IO uses Unix channels. *)
val sync_directory : _ Eio.Path.t -> unit

(** Sync an existing file through a read-only native handle. Requiring write
    access here would prevent recovery of valid immutable entries. *)
val sync_file : _ Eio.Path.t -> unit

val lock_exclusive : _ Eio.File.rw -> bool
val restrict_socket : string -> unit

(** Maximum native pathname socket bytes, excluding its required NUL terminator.
    Uses the compiling platform's sockaddr_un layout. *)
val socket_path_max_bytes : unit -> int

(** Validate an absolute, non-NUL pathname within the native byte bound before
    starting workers or attempting to connect/bind. Errors are Invalid_argument. *)
val validate_socket_path : string -> (unit, Problem.t) result

(** Verify native connects before transmission. A provider without an OS socket
    descriptor supplies its own connect contract. *)
val socket_connected : _ Eio.Resource.t -> bool

(** Bind a validated pathname socket without Eio's pre-bind unlink hook. Native
    acquisition/bind/listen/stat calls run in a system thread; the imported Eio
    listener and cleanup belong to [sw]. Failed bind never unlinks. Cleanup removes
    only the successfully bound device/inode; replaced paths remain untouched.
    Expected cleanup failures invoke [on_cleanup_error] and do not mask startup or
    shutdown errors. Cancellation and unexpected exceptions propagate. *)
val listen_unix
  :  sw:Eio.Switch.t
  -> path:string
  -> backlog:int
  -> on_cleanup_error:(string -> unit)
  -> [ `Generic ] Eio.Net.listening_socket_ty Eio.Resource.t

module Socket_owner : sig
  (** A pathname-scoped exclusive guard, held until the supplied switch closes.
      Aliased parent directories and different registries share this guard. Its
      permanent regular lock file is never unlinked. A synced local ownership
      record identifies only the socket device/inode/change time successfully
      bound by Workgraph. Graceful release clears the record before unlinking.
      This is cooperative local ownership, not an authentication boundary. *)
  type t

  (** A socket's current native identity matches the daemon's last synchronized
      marker. Read-only hint for bounded connection backoff. It neither acquires
      the guard nor proves that a daemon still owns the socket. *)
  val recognizes : fs:_ Eio.Path.t -> path:string -> bool

  (** Acquire before initializing a registry. Refuse held/replaced/symlink guards
      and unknown occupied paths. An abandoned socket is removed only when its
      native device/inode/change time and type match the recognized ownership
      record.
      Connection refusal alone never authorizes removal. A held guard raises
      [Json.Decode_error] with [Conflict] and [Problem.Details.Socket_owner].
      Other expected failures raise [Json.Decode_error] or I/O exceptions;
      cancellation propagates. *)
  val acquire : sw:Eio.Switch.t -> fs:Eio.Fs.dir_ty Eio.Path.t -> path:string -> t

  (** Bind under the guard, sync its identity before listening, and clean up only
      that inode. A crash between bind and identity publication conservatively
      leaves an unrecognized occupied path; no unrecognized path is guessed safe.
      The listener belongs to [sw], which must close before the guard's switch. *)
  val listen
    :  t
    -> sw:Eio.Switch.t
    -> backlog:int
    -> on_cleanup_error:(string -> unit)
    -> [ `Generic ] Eio.Net.listening_socket_ty Eio.Resource.t
end

(** Output sink closed its pipe. Only [write_string] raises this exception;
    transport writes remain ordinary transport failures. CLI entrypoints may
    treat this as quiet successful termination. *)
exception Broken_pipe

(** Resolve an existing native path, including symlinked ancestors. Eio.Path does
    not expose canonical path resolution; the POSIX call runs in a system thread.
    Missing/inaccessible paths raise Unix_error, handled by Disk.protect callers.
    Cancellation propagates. This resolves trusted local paths, not a race-proof
    filesystem security boundary. *)
val realpath : string -> string

val effective_user_id : unit -> int

module Filesystem_space : sig
  (** Caller-available bytes and device identity, observed on one existing real
      directory descriptor. The observation does not reserve any space. *)
  type t = private
    { available_bytes : int64
    ; device : int64
    }

  val inspect : fs:_ Eio.Path.t -> path:string -> (t, Problem.t) Result.t
end

(** Atomic no-replacement publication primitive missing from Eio.Path. Both paths
    must be on one local filesystem. Does not sync or remove the source. *)
val link_exclusive : src:_ Eio.Path.t -> dst:_ Eio.Path.t -> unit

(** Atomic no-replacement rename for directories on macOS/Linux. No fallback to
    overwriting rename is permitted on unsupported kernels/filesystems. *)
val rename_exclusive : src:_ Eio.Path.t -> dst:_ Eio.Path.t -> unit

(** Writes through Eio normally. The pinned POSIX backend cannot poll the macOS
    null character device, so that device alone uses an Eio system-thread native
    write with the descriptor pinned by Eio. Handles short writes and EINTR;
    leaves descriptor ownership and flags unchanged. EPIPE raises Broken_pipe;
    other expected I/O failures raise Json.Decode_error Local_io. Cancellation
    and unexpected exceptions propagate. *)
val write_string : _ Eio.Flow.sink -> string -> unit

(** Best-effort diagnostic output. Suppresses only [Broken_pipe] and expected
    [Local_io] output failures. Cancellation and unexpected exceptions propagate. *)
val write_diagnostic : _ Eio.Flow.sink -> string -> unit
