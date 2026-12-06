open Core

(** An observation of a regular backing file without following a final symlink.
    This is a cache invalidation witness for workspace files on a local
    filesystem. It depends on the visibility of the filesystem's modification
    and change timestamps. *)
module Stamp : sig
  type t

  val read : _ Eio.Path.t -> t
  val equal : t -> t -> bool
end

module Prefix : sig
  type t

  (** [bytes] are the exact prefix read, including any incomplete UTF-8 at the
      byte boundary. [total_bytes] is the backing object's logical size. *)
  val create : bytes:string -> total_bytes:int -> t

  val indexed_outcome : t -> Search.Text.Indexed_outcome.t
  val bytes_read : t -> int
  val total_bytes : t -> int
end

type source =
  | Loose
  | Packed

(** Bounded per-open-store LRU, owned by the serialized persistence domain.
    Stores at most 128 entries, 2 MiB of source prefix bytes and 128 KiB of
    candidate filters. The persistence owner maintains the entries and keys.
    A captured prefix owns independent references to its text and memo. Search
    workers may fill the memo without retaining or accessing this cache.
    The caller keeps the mapping from digest to packed extent stable while the
    store is open and only adds results read under the supplied backing stamp. *)
type t

val create : unit -> t
val clear : t -> unit

type lookup =
  | Miss
  | Current of Prefix.t
  | Changed of Prefix.t

(** [max_bytes] is the exact byte budget at that point in extraction. A
    different budget can trim UTF-8 differently or change later coverage.
    [Changed] is eligible for reuse only after re-verifying the backing object
    against the same digest. *)
val find : t -> source:source -> digest:string -> max_bytes:int -> stamp:Stamp.t -> lookup

val add
  :  t
  -> source:source
  -> digest:string
  -> max_bytes:int
  -> stamp:Stamp.t
  -> Prefix.t
  -> unit
