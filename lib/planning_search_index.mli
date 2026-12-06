open Core

(** Immutable metadata index tied to a planning capture. Byte trigrams use the
    matcher's case folding. A posting is only a candidate for exact substring
    matching. The index is derived from validated state and is not durable. *)
type t

val empty : t
val set : t -> Search.Document.t -> t
val remove : t -> Search.Source.t -> t

(** Attach a target to its direct project, if any, and set whether it
    participates by default. A target with no current documents is ignored. *)
val set_scope : t -> Entity_ref.t -> visible:bool -> project:Id.Project.t option -> t

(** Exact counts before kind and lexical filtering. An absent target or project
    has zero documents. Project counts cover targets explicitly assigned to it. *)
val count : t -> include_archived:bool -> int

val count_target : t -> Entity_ref.t -> include_archived:bool -> int
val count_project : t -> Id.Project.t -> include_archived:bool -> int

(** An ordered superset of matching documents. Needles shorter than three bytes
    and content outside the derived posting budget use the same exact matcher
    via a fallback. Equal field values share postings. A target list limits the lexical search
    and must contain distinct targets. *)
val candidates
  :  t
  -> text:string
  -> kinds:string list option
  -> include_archived:bool
  -> targets:Entity_ref.t list option
  -> scope:(Entity_ref.t -> bool)
  -> count_mode:Search.Count_mode.t
  -> Search.Document.t Sequence.t
