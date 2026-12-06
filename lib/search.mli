open Core

module Source : sig
  type t =
    | Workspace of Id.Workspace.t
    | Project of Id.Project.t
    | Milestone of Id.Milestone.t
    | Ticket of Id.Ticket.t
    | Comment of Id.Comment.t
    | Handoff of Id.Ticket.t
    | Resource of Id.Resource.t
    | Resource_text of Id.Resource.t
    | Fact of
        { scope : Entity_ref.t
        ; key : string
        }
  [@@deriving sexp, compare]

  val kind : t -> string
  val json : t -> revision:int -> Jsonaf.t
end

module Document : sig
  type t =
    { source : Source.t
    ; target : Entity_ref.t
    ; revision : int
    ; fields : (string * string) list
    }
end

(** A compact rejection filter for ASCII case-insensitive substring searches.
    A positive result requires verification against the original field text.
    Signatures of multiple fields may be combined without joining their text. *)
module Signature : sig
  type t

  val of_text : string -> t
  val union : t -> t -> t
  val may_match : t -> query:t -> bool
  val empty : t
end

module Text : sig
  type outcome =
    | Content of
        { text : string
        ; total_bytes : int
        }
    | Invalid_utf8

  type t =
    { id : Id.Resource.t
    ; version : int
    ; digest : string
    ; outcome : outcome
    }

  module Indexed_outcome : sig
    (** A content outcome and a memo for its case-insensitive candidate filter.
        Creation does not scan the text. A query worker computes and atomically
        publishes the immutable filter when it first needs it. Concurrent
        workers can compute equivalent copies. *)
    type t

    val create : outcome -> t
  end

  type extracted = t

  module Capture : sig
    (** Immutable extracted texts with optional candidate filters. The stored
        resource texts and their coverage are independent of candidate matching. *)
    type t

    val of_texts : extracted list -> t

    type indexed =
      { id : Id.Resource.t
      ; version : int
      ; digest : string
      ; indexed_outcome : Indexed_outcome.t
      }

    val of_indexed_texts : indexed list -> t
    val texts : t -> extracted list

    (** Prepare a rejection predicate for the query's byte trigrams. Calling it
        can build a filter on the calling domain. A positive result, including
        all short needles, must use the exact matcher. *)
    val may_match : t -> text:string -> Id.Resource.t -> bool
  end
end

val kinds : string list

type results =
  { items : Jsonaf.t list
  ; total : int
  }

(** ASCII case-insensitive substring matching. Stable source-kind/ID ordering;
    offsets count UTF-8 bytes in the source field, snippets are <=512 bytes. *)
val matches
  :  Document.t list
  -> text:string
  -> kinds:string list option
  -> offset:int
  -> limit:int
  -> results

(** Typed pure match results let public families construct their own exact views
    without parsing an intermediate JSON serializer. Matching order, byte offsets
    and snippet bounds are the same as [matches]. *)
module Match : sig
  type t =
    { field : string
    ; match_offset : int
    ; match_bytes : int
    ; snippet_offset : int
    ; snippet : string
    }
end

module Item : sig
  type t =
    { source : Source.t
    ; target : Entity_ref.t
    ; revision : int
    ; matches : Match.t list
    }
end

module Results : sig
  type t =
    { items : Item.t list
    ; total : int
    }
end

module Count_mode : sig
  type t =
    | Exact
    | Bounded
  [@@deriving equal]
end

module Page : sig
  type remaining =
    | Exact of int
    | Bounded of int option

  type t =
    { items : Item.t list
    ; remaining : remaining
    }
end

(** Candidates must be ordered by [Source.compare]. In bounded mode only, stop
    as soon as a verified match outside the requested page proves continuation.
    [Bounded None] means at least one more match exists and the exact count
    is unknown. *)
val typed_page
  :  Document.t Sequence.t
  -> text:string
  -> kinds:string list option
  -> offset:int
  -> limit:int
  -> count_mode:Count_mode.t
  -> Page.t

val typed_matches
  :  Document.t list
  -> text:string
  -> kinds:string list option
  -> offset:int
  -> limit:int
  -> Results.t
