open Core

(** Current portable canonical file schemas. Readers reject unknown fields and
    versions before replay. Constructors validate exactly the same invariants as
    readers. JSON integers are canonical nonnegative signed-int64 decimal strings;
    planning positions additionally observe a storage safety ceiling. *)
module Descriptor : sig
  type t

  val create : workspace:Id.Workspace.t -> name:string -> (t, Problem.t) Result.t
  val of_json : Jsonaf.t -> (t, Problem.t) Result.t

  (** Validate the released Workgraph 0.8.3 descriptor for upgrade or restore.
      Format 6 has no capacity field and uses the default limits. *)
  val released_v6_of_json : Jsonaf.t -> (t, Problem.t) Result.t

  val to_json : t -> Jsonaf.t
  val workspace : t -> Id.Workspace.t
  val name : t -> string
  val capacity : t -> Admission.Profile.t
  val with_capacity : t -> Admission.Profile.t -> t
end

module Head : sig
  type t

  val create : sequence:int -> digest:string option -> (t, Problem.t) Result.t
  val of_json : Jsonaf.t -> (t, Problem.t) Result.t
  val to_json : t -> Jsonaf.t
  val sequence : t -> int
  val digest : t -> string option
end

module Transaction : sig
  type t

  (** Checks receipt identity, event actor/revision, hash syntax, predecessor shape,
      and the durable response envelope. The opaque command result is retained.
      Hash-chain membership is checked by the store using the original file bytes. *)
  val of_json : Jsonaf.t -> (t, Problem.t) Result.t

  val to_json : t -> Jsonaf.t
  val workspace : t -> Id.Workspace.t
  val sequence : t -> int
  val previous : t -> string option
  val key : t -> string
  val request_hash : t -> string
  val events : t -> Jsonaf.t

  (** Expose the validated event envelope so replay can reuse its attribution
      and version checks. The original JSON is available through [events]. *)
  val validated_events : t -> Storage_event.t

  val response : t -> Jsonaf.t
end
