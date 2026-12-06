(** Run the daemon. One main-domain dispatcher owns state; a bounded worker
    domain owns serialized persistence operations. Two read-worker domains serve
    history: current/cached reads and search/cold ancestor reconstruction have
    independent bounded admission (16 outstanding reads per lane). All searches
    share a worker-owned index; each worker retains indices for at most eight
    recently used roots, replacing entries on root-generation changes.
    Historical reconstruction never accesses the mutable journal owner; immutable
    captures pin the root until completion, including expected-error results.
    Dispatcher and each read worker retain at most eight cached captures with a
    16MiB metadata accounting budget each (48MiB aggregate accounting, not a heap
    bound; queued captures/current state are additional). Root generations prevent
    reuse across reopen/restore. Payload reads still verify the requested complete
    blob, so byte-range size alone does not bound their latency.
    Connection handlers reserve announced frame bytes before allocation. Parked
    observers and the short reads they issue have separate capacity limits.
    Planning and history wakeups use workspace-local conditions. Eligible planning writes already waiting for the same workspace share a journal
    sync by default. A lone write starts immediately. The dispatcher
    publishes state and signals its observers only after durable commit.
    Selected pure planning reads (including ticket.context, ticket.list and comment.list)
    may run on the service domain while a write waits for disk. They capture the
    most recently published state at execution. An overlapping read may see the
    previous revision, and a read started after acknowledgement sees that write
    or a later revision within the same open workspace generation. Pending
    workspace lifecycle operations retain FIFO dispatch. One planning change-feed read
    (direct or inside changes.wait) may reserve service between dispatcher turns
    or during planning publication. Both paths share the per-turn allowance.
    History feeds continue through the storage owner. The dispatcher retires
    completed buffered flushes between foreground turns.
    During planning journal I/O for the same workspace, a fresh inline buffered
    append or its pending retry may receive acceptance on the service domain.
    A request that needs disk validation or a resource version stays in order
    with its successors. Pending lifecycle operations retain their ordering.
    daemon.load samples ingress on its owning domain even while dispatch is
    waiting on disk.
    Admission canonicalizes workspace/restore
    roots and export destinations and rejects overlap with registered/reserved
    storage or the registry. This is trusted-local ownership, not protection
    against concurrent external filesystem replacement. Validates the native socket
    path byte bound before starting workers. Concise lifecycle diagnostics identify
    registry/socket paths; ready is emitted only after successful initialization
    and bind. A pathname-scoped exclusive owner guard is acquired before registry
    initialization. Only an abandoned socket matching its synced native identity
    is recovered; unknown occupied paths refuse startup, and connection refusal
    never proves stale ownership. Failed bind never unlinks another listener's
    socket. Diagnostic pipe failures
    do not stop service; cancellation and unexpected errors propagate. *)
val run : env:Eio_unix.Stdenv.base -> registry:string -> socket:string -> unit

(** As [run], with optional promotion of one queued ticket.context or
    ticket.list during a slow planning commit. A pending lifecycle change keeps
    the request in FIFO order. [run] leaves queued ticket reads in FIFO order. *)
val run_with_read_scheduling
  :  promote_waiting_reads:bool
  -> env:Eio_unix.Stdenv.base
  -> registry:string
  -> socket:string
  -> unit

(** As [run], with independent controls for queued ticket reads and grouped
    publication of consecutive planning writes to a single workspace. Only
    already-waiting work is grouped. Each member has its own durable receipt. *)
val run_with_scheduling
  :  group_planning_writes:bool
  -> promote_waiting_reads:bool
  -> env:Eio_unix.Stdenv.base
  -> registry:string
  -> socket:string
  -> unit

(** As [run_with_scheduling], with validated limits for forming groups.
    [None] uses individual commits. [Some limits] groups already-waiting
    planning writes within the supplied limits. The dispatcher prepares each group;
    the persistence domain syncs it before acknowledgement. *)
val run_with_planning_groups
  :  planning_group_limits:Planning_group_limits.t option
  -> promote_waiting_reads:bool
  -> env:Eio_unix.Stdenv.base
  -> registry:string
  -> socket:string
  -> unit

(** As [run_with_planning_groups], with one or two independently admitted
    planning searches. A separate domain updates immutable planning indexes after
    durable publication. Indexed searches may lag and a published search waits on
    its own fiber. Queued workspaces take turns as capacity becomes free.
    The default in all other entry points is one worker. *)
val run_with_search_workers
  :  search_workers:int
  -> planning_group_limits:Planning_group_limits.t option
  -> promote_waiting_reads:bool
  -> env:Eio_unix.Stdenv.base
  -> registry:string
  -> socket:string
  -> unit

(** Select the history acknowledgement policy for the lifetime of the daemon. *)
val run_with_history_policy
  :  history_durability:History_command.durability
  -> search_workers:int
  -> planning_group_limits:Planning_group_limits.t option
  -> promote_waiting_reads:bool
  -> env:Eio_unix.Stdenv.base
  -> registry:string
  -> socket:string
  -> unit

(** Serve an already prepared listener using the same dispatcher and disk
    workers as [run]. The caller owns the listener's lifetime and endpoint
    permissions. Unlike [run], this does not install process signal handlers.
    A valid [daemon.shutdown] gets a bounded response-write attempt before
    cancellation begins, including when its peer disconnects. Admitted work
    drains before [serve] returns. A shutdown reply is not a process-exit signal.
    This also permits deterministic in-memory transport tests without binding
    an operating-system socket. *)
val serve
  :  env:Eio_unix.Stdenv.base
  -> registry:string
  -> listener:[ `Generic ] Eio.Net.listening_socket_ty Eio.Resource.t
  -> unit

(** Prepared-listener variant with an explicit history acknowledgement policy. *)
val serve_with_history_policy
  :  history_durability:History_command.durability
  -> env:Eio_unix.Stdenv.base
  -> registry:string
  -> listener:[ `Generic ] Eio.Net.listening_socket_ty Eio.Resource.t
  -> unit
