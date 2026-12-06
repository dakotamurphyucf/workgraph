open Core

module Query : sig
  module Filter : sig
    type t =
      { text : string option
      ; project_id : Id.Project.t option
      ; milestone_id : Id.Milestone.t option
      ; status : Workflow.Category.t option
      ; assignee_id : Id.Actor.t option
      ; label_id : Id.Label.t option
      ; priority : int option
      }
  end

  module Search_kind : sig
    type t =
      | Workspace
      | Project
      | Milestone
      | Ticket
      | Comment
      | Handoff
      | Resource
      | Resource_text
      | Fact
  end

  module Search_freshness : sig
    type t =
      | Indexed
      | Published
    [@@deriving equal]

    val codec : t Api_codec.t
  end

  (** Ready/readiness run selectors are explicit, never context defaults. A
      selected registered run supplies its recorded actor and full claim plus
      new-attempt admission; unknown runs reject and terminal runs have no work.
      The mutually exclusive candidate selector checks supplied actor/capabilities
      without registering a run and discloses run-dependent unknown checks.
      Omission preserves the graph view. [leaf_only] excludes parents with
      unfinished children, and never claims or reserves anything. *)
  type t =
    | Activity_since of
        { after : int
        ; target : Entity_ref.t option
        ; actor_id : Id.Actor.t option
        }
    | Search of
        { text : string
        ; project_id : Id.Project.t option
        ; target : Entity_ref.t option
        ; kinds : Search_kind.t list option
        ; count_mode : Search.Count_mode.t
        ; freshness : Search_freshness.t
        }
    | Workspace_overview of
        { actor_id : Id.Actor.t option
        ; run_id : Id.Run.t option
        }
    | Project_brief of Id.Project.t
    | Ticket_context of Id.Ticket.t
    | Ticket_list of Filter.t
    | Ticket_ready of
        { filter : Filter.t
        ; selector : Readiness_selector.t
        ; leaf_only : bool
        }
    | Ticket_readiness of
        { ticket_id : Id.Ticket.t
        ; selector : Readiness_selector.t
        }
    | Ticket_blockers of Id.Ticket.t
    | Ticket_resolve of string
    | Handoff_get of Id.Ticket.t
    | Handoff_history of Id.Ticket.t

  type request

  val query : request -> t
  val offset : request -> int
  val limit : request -> int
  val at_revision : request -> int option
  val include_archived : request -> bool
  val max_bytes : request -> int
  val search_count_mode : Search.Count_mode.t Api_codec.t
  val decode : method_:string -> params:Jsonaf.t -> (request, Problem.t) Result.t
end

(** Actual declarations generate public schema and execute runtime decoding/result
    validation. Optional null rejects. Public selectors resolve literal IDs only. *)
val methods : Api_method.Packed.t list

val request_codec : method_:string -> Jsonaf.t Api_codec.t option
val response_codec : method_:string -> Jsonaf.t Api_codec.t option
val validate_result : method_:string -> Jsonaf.t -> unit
