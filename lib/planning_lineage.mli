open Core

(** SHA256 of exact contiguous retained audit prefix through a workspace
    revision; zero denotes the empty prefix. One current schema, no alternate
    cursor format. Private helper shared by changes.read and activity.digest. *)
type t

val of_activity : Jsonaf.t list -> through:int -> (t, Problem.t) Result.t
val through : t -> int
val digest : t -> string
val equal : t -> t -> bool

(** One traversal can validate an older checkpoint while hashing a new upper
    capture. This preserves existing changes.read cursor behavior. *)
val with_checkpoint
  :  Jsonaf.t list
  -> through:int
  -> checkpoint:int option
  -> (t * string option, Problem.t) Result.t

type capture = t

module Index : sig
  (** Immutable, derived planning index. Each append checks and hashes one
      contiguous audit entry. Appends share prefixes with the previous capture.
      Nothing in the index is serialized. *)
  type t

  val empty : t
  val revision : t -> int
  val append : t -> event:Jsonaf.t -> (t, Problem.t) Result.t

  (** Also return the number of canonical bytes in the audit entry. *)
  val append_with_size : t -> event:Jsonaf.t -> (t * int, Problem.t) Result.t

  (** Read retained digests without hashing the corresponding audit entries. *)
  val with_checkpoint
    :  t
    -> through:int
    -> checkpoint:int option
    -> (capture * string option, Problem.t) Result.t

  (** Ascending audit entries strictly after [after] and at most [through].
      The range starts with a logarithmic seek. An empty range needs no seek. *)
  val entries : t -> after:int -> through:int -> Jsonaf.t Sequence.t
end
