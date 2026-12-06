open Core

module Exclusion : sig
  type t =
    | Already_cold
    | Nonterminal
    | Claimed
    | Active_attempt
    | Active_run
    | Active_session
    | Unknown_activity
    | Recent_activity
  [@@deriving sexp, equal]

  val name : t -> string
end

module Candidate : sig
  type t = private
    { ticket : Id.Ticket.t
    ; revision : int
    ; updated_unix_ms : int64 option
    ; exclusions : Exclusion.t list
    }
  [@@deriving sexp]

  val create
    :  ticket:Id.Ticket.t
    -> revision:int
    -> updated_unix_ms:int64 option
    -> exclusions:Exclusion.t list
    -> t

  val eligible : t -> bool
  val compare : t -> t -> int
  val with_active_session : t -> t
end

module Entry : sig
  (** Manifest entry identifying the exact archived ticket projection. The digest
      covers the canonical archive bytes, including the workspace and ticket. *)
  type t = private
    { ticket : Id.Ticket.t
    ; revision : int
    ; cutoff_unix_ms : int64
    ; digest : string
    }
  [@@deriving sexp_of]

  val create
    :  ticket:Id.Ticket.t
    -> revision:int
    -> cutoff_unix_ms:int64
    -> digest:string
    -> (t, Problem.t) Result.t

  val codec : t Api_codec.t
  val jsonaf_of_t : t -> Jsonaf.t
  val t_of_jsonaf : Jsonaf.t -> t
  val t_of_sexp : Sexp.t -> t
end

module Report : sig
  type t = private
    { archived_tickets : int
    ; archive_bytes : int
    ; reclaimed_bytes : int
    ; workspace_revision : int
    }
  [@@deriving sexp_of]

  (** [reclaimed_bytes] is zero while the shared journal remains authoritative. *)
  val create : archived_tickets:int -> archive_bytes:int -> workspace_revision:int -> t

  val to_json : t -> Jsonaf.t
end

val max_cohort : int
val max_archive_bytes : int
val max_cohort_bytes : int

(** Explicit UTC timestamps only. Absent, invalid and out-of-range times do not
    establish a retention age. *)
val timestamp_ms : string -> int64 option
