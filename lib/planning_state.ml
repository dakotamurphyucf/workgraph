open Core

let unwrap_domain = function
  | Ok value -> value
  | Error error -> raise (Json.Decode_error error)
;;

open Ppx_jsonaf_conv_lib.Jsonaf_conv.Primitives

module Revision = struct
  type t = int [@@deriving sexp]

  let jsonaf_of_t = Json.int
  let t_of_jsonaf = Json.integer
end

module Workspace_settings = struct
  type t =
    { description : string
    ; instructions : string
    ; summary : string
    ; revision : Revision.t
    ; name : string option
    ; archived : bool
    }
  [@@deriving sexp, jsonaf]

  let empty =
    { description = ""
    ; instructions = ""
    ; summary = ""
    ; revision = 0
    ; name = None
    ; archived = false
    }
  ;;
end

module Project = struct
  type t =
    { id : Id.Project.t
    ; title : string
    ; description : string
    ; revision : Revision.t
    ; status : Domain_command.Status.t
    ; priority : Revision.t
    ; summary : string
    ; acceptance_criteria : string
    ; archived : bool
    ; handoff : Project_completion.Handoff.t option
    }
  [@@deriving sexp, jsonaf]
end

module Milestone = struct
  type t =
    { id : Id.Milestone.t
    ; project : Id.Project.t
    ; title : string
    ; description : string
    ; target_date : string option
    ; status : Domain_command.Status.t
    ; revision : Revision.t
    ; archived : bool
    }
  [@@deriving sexp, jsonaf]
end

module Claim = struct
  type t =
    { actor : Id.Actor.t
    ; run_id : Id.Run.t option
    ; token : Revision.t
    ; lease : Allocation_lease.t
    }
  [@@deriving sexp, jsonaf]
end

module Hold = struct
  type t =
    { actor : Id.Actor.t
    ; reason : string
    ; timestamp : string
    }
  [@@deriving sexp, jsonaf]
end

module Waiver = struct
  type t =
    { prerequisite : Id.Ticket.t
    ; actor : Id.Actor.t
    ; reason : string
    ; timestamp : string
    }
  [@@deriving sexp, jsonaf]
end

module Reassessment = struct
  type t =
    { prerequisite : Id.Ticket.t
    ; reopened_revision : Revision.t
    ; reason : string
    ; actor : Id.Actor.t
    ; timestamp : string
    }
  [@@deriving sexp, jsonaf]
end

module Ticket = struct
  type t =
    { id : Id.Ticket.t
    ; display_key : string
    ; title : string
    ; description : string
    ; project : Id.Project.t option
    ; membership_revision : Revision.t
    ; parent : Id.Ticket.t option
    ; milestone : Id.Milestone.t option
    ; archived : bool
    ; status_id : Id.Status.t option
    ; priority : Revision.t
    ; assignee : Id.Actor.t option
    ; labels : Id.Label.t list
    ; acceptance_criteria : string
    ; status : Domain_command.Status.t
    ; revision : Revision.t
    ; hold : Hold.t option
    ; waivers : Waiver.t list
    ; prerequisites : Id.Ticket.t list
    ; related : Id.Ticket.t list
    ; claim : Claim.t option
    ; created_order : Revision.t
    ; reopened_token : Revision.t option
    ; reassessments : Reassessment.t list
    ; created_sequence : Revision.t
    ; created_at : string
    ; updated_at : string
    ; next_token : Revision.t
    }
  [@@deriving sexp, jsonaf]

  let decoded_t_of_jsonaf = t_of_jsonaf

  let t_of_jsonaf json =
    let ticket = decoded_t_of_jsonaf json in
    if ticket.membership_revision <= 0
    then Json.fail Invalid_argument "Ticket membership revision must be positive";
    ticket
  ;;

  let decoded_t_of_sexp = t_of_sexp

  let t_of_sexp sexp =
    let ticket = decoded_t_of_sexp sexp in
    if ticket.membership_revision <= 0
    then Sexplib.Conv.of_sexp_error "Ticket membership revision must be positive" sexp;
    ticket
  ;;
end

let ticket_after_recovery_exn (ticket : Ticket.t) ~recovery =
  let request = recovery.Ticket_recovery.request in
  if not (Id.Ticket.equal request.ticket_id ticket.id)
  then Json.fail Conflict "Recovery ticket differs from projected ticket";
  let claim =
    match ticket.claim with
    | Some claim -> claim
    | None -> Json.fail Stale_claim "Recovery ticket has no owner"
  in
  (match
     Ticket_lifecycle.Recovery.validate_owner
       request
       ~revision:ticket.revision
       ~actor:claim.actor
       ~run:claim.run_id
       ~token:claim.token
       ~lease_revision:(Allocation_lease.revision claim.lease)
   with
   | Ok () -> ()
   | Error problem -> raise (Json.Decode_error problem));
  if ticket.revision = Int.max_value then Json.fail Conflict "Ticket revision exhausted";
  let status, status_id =
    match request.disposition with
    | Preserve_status -> ticket.status, ticket.status_id
    | Requeue -> Domain_command.Status.Todo, None
  in
  { ticket with
    claim = None
  ; status
  ; status_id
  ; revision = ticket.revision + 1
  ; updated_at = recovery.timestamp
  }
;;

module Handoff = struct
  type t =
    { ticket : Id.Ticket.t
    ; actor : Id.Actor.t
    ; summary : string
    ; next_steps : string
    ; evidence : string
    ; revision : Revision.t
    ; objective : string
    ; completed : string
    ; decisions : string
    ; blockers : string
    ; resources : Id.Resource.t list
    ; timestamp : string
    ; covers_through : Revision.t
    }
  [@@deriving sexp, jsonaf]
end

module Policy_change = struct
  type t = Agent_run_policy.Change.t [@@deriving sexp]

  let jsonaf_of_t = Agent_run_policy.Change.to_json

  let t_of_jsonaf json =
    match Agent_run_policy.Change.of_json json with
    | Ok change -> change
    | Error error -> raise (Json.Decode_error error)
  ;;
end

module Event = struct
  type t =
    | Facts_changed of Facts.Change.t
    | Communication_changed of Communication.Change.t
    | Agent_run_changed of Agent_run.Change.t
    | Hierarchy_policy_put of Hierarchy_policy.Definition.t
    | Amendment_changed of Ticket_amendment.Change.t
    | Amendment_unchanged of Ticket_amendment.Acknowledgement.t
    | Evidence_changed of Evidence.Change.t
    | Policy_changed of Policy_change.t
    | Policy_unchanged of Policy_change.t
    | Allocation_empty of
        { run : Id.Run.t
        ; attempt : Attempt.Id.t
        }
    | Settings_changed of Workflow.Change.t
    | Workspace_updated of Workspace_settings.t
    | Project_put of Project.t
    | Milestone_put of Milestone.t
    | Ticket_put of Ticket.t
    | Ticket_cold of Ticket_retention.Entry.t
    | Ticket_recovered of Ticket_recovery.t
    | Signal_receipt of External_condition.Repeat.t
    | Comment_changed of Discussion.Change.t
    | Handoff_put of Handoff.t
    | Resource_changed of Resource.Change.t
  [@@deriving sexp, jsonaf]
end

module Search_document = struct
  let create source target revision fields =
    { Search.Document.source; target; revision; fields }
  ;;

  let workspace ~workspace ~name (settings : Workspace_settings.t) =
    create
      (Workspace workspace)
      Workspace
      settings.revision
      [ "name", Option.value settings.name ~default:name
      ; "description", settings.description
      ; "instructions", settings.instructions
      ; "summary", settings.summary
      ]
  ;;

  let project (project : Project.t) =
    create
      (Project project.id)
      (Project project.id)
      project.revision
      [ "title", project.title
      ; "description", project.description
      ; "summary", project.summary
      ; "acceptance_criteria", project.acceptance_criteria
      ]
  ;;

  let milestone (milestone : Milestone.t) =
    create
      (Milestone milestone.id)
      (Milestone milestone.id)
      milestone.revision
      [ "title", milestone.title; "description", milestone.description ]
  ;;

  let ticket (ticket : Ticket.t) =
    create
      (Ticket ticket.id)
      (Ticket ticket.id)
      ticket.revision
      [ "title", ticket.title
      ; "description", ticket.description
      ; "acceptance_criteria", ticket.acceptance_criteria
      ]
  ;;

  let handoff (handoff : Handoff.t) =
    create
      (Handoff handoff.ticket)
      (Ticket handoff.ticket)
      handoff.revision
      [ "summary", handoff.summary
      ; "objective", handoff.objective
      ; "completed", handoff.completed
      ; "decisions", handoff.decisions
      ; "blockers", handoff.blockers
      ; "next_steps", handoff.next_steps
      ; "evidence", handoff.evidence
      ]
  ;;

  let resource (resource : Resource.t) =
    create
      (Resource resource.id)
      (Resource resource.id)
      resource.revision
      [ "title", resource.metadata.title
      ; "filename", resource.metadata.filename
      ; "description", resource.metadata.description
      ]
  ;;
end

type t =
  { workspace : Id.Workspace.t
  ; name : string
  ; revision : int
  ; capacity : Admission.Profile.t
  ; settings : Workspace_settings.t
  ; workflow : Workflow.t
  ; projects : Project.t Id.Project.Map.t
  ; milestones : Milestone.t Id.Milestone.Map.t
  ; tickets : Ticket.t Id.Ticket.Map.t
  ; cold_tickets : Id.Ticket.Set.t
  ; ticket_archives : Ticket_retention.Entry.t Id.Ticket.Map.t
  ; search_index : Planning_search_index.t
  ; search_index_revision : int
  ; resources_by_target :
      (Entity_ref.t, Id.Resource.Set.t, Entity_ref.comparator_witness) Map.t
  ; children_by_parent : Id.Ticket.Set.t Id.Ticket.Map.t
  ; ticket_keys : Id.Ticket.t String.Map.t
  ; ticket_recoveries : Ticket_recovery.t Coordination_id.Recovery.Map.t
  ; discussion : Discussion.t
  ; facts : Facts.t
  ; communication : Communication.t
  ; agent_runs : Agent_run.t
  ; hierarchy_policies : Hierarchy_policy.Definition.t Id.Ticket.Map.t
  ; amendments : Ticket_amendment.t
  ; evidence : Evidence.t
  ; policies : Agent_run_policy.t
  ; handoffs : Handoff.t Id.Ticket.Map.t
  ; resources : Resource.t Id.Resource.Map.t
  ; activity : Jsonaf.t list
  ; activity_by_target :
      (Entity_ref.t, Jsonaf.t list, Entity_ref.comparator_witness) Map.t
  ; activity_index : Planning_lineage.Index.t
  ; retained_bytes : int
  }

let revision t = t.revision

let amendment_ownership t id =
  Option.bind (Map.find t.tickets id) ~f:(fun ticket ->
    Option.map ticket.Ticket.claim ~f:(fun claim ->
      { Ticket_amendment.Ownership.actor = claim.Claim.actor
      ; run = claim.run_id
      ; token = claim.token
      }))
;;

let check_amendments_complete t ticket =
  match
    Ticket_amendment.ensure_can_complete
      t.amendments
      ~ticket:ticket.Ticket.id
      ~ownership:(amendment_ownership t ticket.id)
  with
  | Ok () -> ()
  | Error error -> raise (Json.Decode_error error)
;;

let evidence_ticket_context t id =
  Option.map (Map.find t.tickets id) ~f:(fun ticket ->
    let current_token =
      if ticket.Ticket.next_token > 1 then Some (ticket.next_token - 1) else None
    in
    let ownership =
      Option.map ticket.claim ~f:(fun claim ->
        { Evidence.Ticket_context.Ownership.token = claim.Claim.token
        ; actor = claim.actor
        ; run = claim.run_id
        })
    in
    let attempt =
      Option.bind current_token ~f:(fun token ->
        Agent_run.latest_attempt_for_ticket t.agent_runs ~ticket:id ~token
        |> Option.map ~f:(fun attempt -> attempt.Attempt.id))
    in
    { Evidence.Ticket_context.project = ticket.project
    ; membership_revision = ticket.membership_revision
    ; minimum_reopening_token = ticket.reopened_token
    ; current_token
    ; ownership
    ; attempt
    })
;;

let workspace t = t.workspace
let name t = Option.value t.settings.name ~default:t.name
let archived t = t.settings.archived

let empty_with_capacity ~capacity ~workspace ~name =
  if String.is_empty (String.strip name) || String.length name > 512
  then Error (Problem.create Invalid_argument "workspace name requires 1..512 bytes")
  else
    Ok
      { workspace
      ; name
      ; revision = 0
      ; capacity
      ; settings = Workspace_settings.empty
      ; workflow = Workflow.empty
      ; projects = Id.Project.Map.empty
      ; milestones = Id.Milestone.Map.empty
      ; tickets = Id.Ticket.Map.empty
      ; cold_tickets = Id.Ticket.Set.empty
      ; ticket_archives = Id.Ticket.Map.empty
      ; search_index =
          Planning_search_index.set
            Planning_search_index.empty
            (Search_document.workspace ~workspace ~name Workspace_settings.empty)
      ; search_index_revision = 0
      ; resources_by_target = Map.empty (module Entity_ref)
      ; children_by_parent = Id.Ticket.Map.empty
      ; ticket_keys = String.Map.empty
      ; ticket_recoveries = Coordination_id.Recovery.Map.empty
      ; discussion = Discussion.empty
      ; facts = Facts.empty
      ; communication = Communication.empty
      ; agent_runs = Agent_run.empty
      ; hierarchy_policies = Id.Ticket.Map.empty
      ; amendments = Ticket_amendment.empty
      ; evidence = Evidence.empty
      ; policies = Agent_run_policy.empty
      ; handoffs = Id.Ticket.Map.empty
      ; resources = Id.Resource.Map.empty
      ; activity = []
      ; activity_by_target = Map.empty (module Entity_ref)
      ; activity_index = Planning_lineage.Index.empty
      ; retained_bytes = 0
      }
;;

let empty = empty_with_capacity ~capacity:Admission.Profile.default
let require condition kind message = if not condition then Json.fail kind message

let find_ticket t id =
  match Map.find t.tickets id with
  | Some ticket -> ticket
  | None -> Json.fail Not_found ("ticket not found: " ^ Id.Ticket.to_string id)
;;

let hot_ticket_count t = Map.length t.tickets - Set.length t.cold_tickets

let terminal_ticket (ticket : Ticket.t) =
  match ticket.status with
  | Done | Canceled -> true
  | Backlog | Todo | In_progress -> false
;;

let latest_ticket_activity t (ticket : Ticket.t) =
  let target = Entity_ref.Ticket ticket.id in
  let timestamp = Ticket_retention.timestamp_ms in
  let observed activity = timestamp (Json.text (Json.field activity "timestamp")) in
  match timestamp ticket.updated_at, Map.find t.activity_by_target target with
  | Some updated, Some (latest :: remaining) ->
    Option.map (observed latest) ~f:(fun latest ->
      List.fold remaining ~init:(Int64.max updated latest) ~f:(fun latest activity ->
        Option.value_map (observed activity) ~default:latest ~f:(Int64.max latest)))
  | Some updated, (None | Some []) -> Some updated
  | None, _ -> None
;;

let ticket_retention_candidate t ~cutoff_unix_ms id =
  let ticket = find_ticket t id in
  let terminal = terminal_ticket ticket in
  let cold = Set.mem t.cold_tickets id in
  let updated_unix_ms =
    if terminal && not cold
    then latest_ticket_activity t ticket
    else Ticket_retention.timestamp_ms ticket.updated_at
  in
  let attempts = Agent_run.attempts_for_ticket t.agent_runs id in
  let active_run =
    List.exists attempts ~f:(fun attempt ->
      match Agent_run.get_run t.agent_runs attempt.Attempt.run with
      | Some run -> not (Agent_run.Status.terminal run.status)
      | None -> true)
  in
  let exclusions =
    let open Ticket_retention.Exclusion in
    List.filter_map
      [ cold, Already_cold
      ; not terminal, Nonterminal
      ; Option.is_some ticket.claim, Claimed
      ; Map.mem (Agent_run.active_attempts_by_ticket t.agent_runs) id, Active_attempt
      ; active_run, Active_run
      ; Option.is_none updated_unix_ms, Unknown_activity
      ; ( Option.exists updated_unix_ms ~f:(fun updated ->
            Int64.(updated > cutoff_unix_ms))
        , Recent_activity )
      ]
      ~f:(fun (applies, reason) -> Option.some_if applies reason)
  in
  Ticket_retention.Candidate.create
    ~ticket:id
    ~revision:ticket.revision
    ~updated_unix_ms
    ~exclusions
;;

let ticket_retention_candidates t ~cutoff_unix_ms =
  Map.keys t.tickets
  |> List.map ~f:(ticket_retention_candidate t ~cutoff_unix_ms)
  |> List.sort ~compare:Ticket_retention.Candidate.compare
;;

let ticket_archive_bytes t id =
  Json.canonical
    (Json.obj
       [ "version", Json.string "1"
       ; "workspace_id", Id.Workspace.jsonaf_of_t t.workspace
       ; "ticket", Ticket.jsonaf_of_t (find_ticket t id)
       ])
;;

let mark_ticket_cold t (entry : Ticket_retention.Entry.t) =
  let current =
    ticket_retention_candidate t ~cutoff_unix_ms:entry.cutoff_unix_ms entry.ticket
  in
  require
    (Ticket_retention.Candidate.eligible current && current.revision = entry.revision)
    Conflict
    "ticket is no longer eligible for terminal retention";
  let bytes = ticket_archive_bytes t entry.ticket in
  require
    (String.length bytes <= Ticket_retention.max_archive_bytes
     && String.equal (Json.hash bytes) entry.digest)
    Corrupt_store
    "ticket archive digest differs from the retained projection";
  { t with
    cold_tickets = Set.add t.cold_tickets entry.ticket
  ; ticket_archives = Map.set t.ticket_archives ~key:entry.ticket ~data:entry
  }
;;

let find_project t id =
  match Map.find t.projects id with
  | Some project -> project
  | None -> Json.fail Not_found ("project not found: " ^ Id.Project.to_string id)
;;

let find_milestone t id =
  match Map.find t.milestones id with
  | Some milestone -> milestone
  | None -> Json.fail Not_found ("milestone not found: " ^ Id.Milestone.to_string id)
;;

let validate_target t = function
  | Entity_ref.Workspace -> ()
  | Project id -> ignore (find_project t id : Project.t)
  | Milestone id -> ignore (find_milestone t id : Milestone.t)
  | Ticket id -> ignore (find_ticket t id : Ticket.t)
  | Resource id -> require (Map.mem t.resources id) Not_found "resource not found"
;;

let active_scope t (ticket : Ticket.t) =
  (not t.settings.archived)
  && (not ticket.archived)
  && Option.for_all ticket.project ~f:(fun id -> not (find_project t id).archived)
  && Option.for_all ticket.milestone ~f:(fun id -> not (find_milestone t id).archived)
;;

let rec search_visible t = function
  | Entity_ref.Workspace -> true
  | Project id -> not (find_project t id).archived
  | Milestone id ->
    let milestone = find_milestone t id in
    (not milestone.archived) && search_visible t (Project milestone.project)
  | Ticket id -> active_scope t (find_ticket t id)
  | Resource id -> not (Map.find_exn t.resources id).metadata.archived
;;

let search_project t = function
  | Entity_ref.Workspace | Resource _ -> None
  | Project id -> Some id
  | Milestone id -> Some (find_milestone t id).project
  | Ticket id -> (find_ticket t id).project
;;

let set_search_scope t index target =
  Planning_search_index.set_scope
    index
    target
    ~visible:(search_visible t target)
    ~project:(search_project t target)
;;

let update_ticket_visibility t index ~in_scope =
  Map.fold t.tickets ~init:index ~f:(fun ~key ~data index ->
    if in_scope data then set_search_scope t index (Ticket key) else index)
;;

let index_search_workspace t ~previous =
  let search_index =
    Planning_search_index.set
      t.search_index
      (Search_document.workspace ~workspace:t.workspace ~name:t.name t.settings)
  in
  let search_index =
    if Bool.equal previous.settings.archived t.settings.archived
    then search_index
    else update_ticket_visibility t search_index ~in_scope:(fun _ -> true)
  in
  { t with search_index }
;;

let index_search_project t ~previous id =
  let project = find_project t id in
  let search_index =
    Planning_search_index.set t.search_index (Search_document.project project)
  in
  let was_archived =
    Option.value_map (Map.find previous.projects id) ~default:false ~f:(fun old ->
      old.archived)
  in
  let search_index = set_search_scope t search_index (Project id) in
  if Bool.equal was_archived project.archived
  then { t with search_index }
  else (
    let search_index =
      Map.fold t.milestones ~init:search_index ~f:(fun ~key ~data index ->
        if Id.Project.equal id data.project
        then set_search_scope t index (Milestone key)
        else index)
    in
    let search_index =
      update_ticket_visibility t search_index ~in_scope:(fun ticket ->
        Option.exists ticket.project ~f:(Id.Project.equal id))
    in
    { t with search_index })
;;

let index_search_milestone t ~previous id =
  let milestone = find_milestone t id in
  let search_index =
    Planning_search_index.set t.search_index (Search_document.milestone milestone)
  in
  let target = Entity_ref.Milestone id in
  let search_index = set_search_scope t search_index target in
  let visibility_changed =
    Option.exists (Map.find previous.milestones id) ~f:(fun before ->
      (not (Bool.equal before.archived milestone.archived))
      || not (Id.Project.equal before.project milestone.project))
  in
  let search_index =
    if visibility_changed
    then
      update_ticket_visibility t search_index ~in_scope:(fun ticket ->
        Option.exists ticket.milestone ~f:(Id.Milestone.equal id))
    else search_index
  in
  { t with search_index }
;;

let put_resource t (resource : Resource.t) =
  let id = resource.id in
  let current_targets = resource.metadata.targets in
  let previous_targets =
    Option.value_map (Map.find t.resources id) ~default:[] ~f:(fun resource ->
      resource.metadata.targets)
  in
  let resources_by_target =
    if List.equal Entity_ref.equal previous_targets current_targets
    then t.resources_by_target
    else (
      let removed =
        List.fold previous_targets ~init:t.resources_by_target ~f:(fun index target ->
          Map.change index target ~f:(fun ids ->
            Option.bind ids ~f:(fun ids ->
              let remaining = Set.remove ids id in
              Option.some_if (not (Set.is_empty remaining)) remaining)))
      in
      List.fold current_targets ~init:removed ~f:(fun index target ->
        Map.update index target ~f:(fun previous ->
          Set.add (Option.value previous ~default:Id.Resource.Set.empty) id)))
  in
  { t with resources = Map.set t.resources ~key:id ~data:resource; resources_by_target }
;;

let index_search_resource t id =
  let resource = Map.find_exn t.resources id in
  let search_index =
    Planning_search_index.set t.search_index (Search_document.resource resource)
  in
  let search_index = set_search_scope t search_index (Resource id) in
  { t with search_index }
;;

let index_search_ticket t id =
  let search_index =
    Planning_search_index.set t.search_index (Search_document.ticket (find_ticket t id))
  in
  { t with search_index = set_search_scope t search_index (Ticket id) }
;;

let index_search_handoff t id =
  let document = Search_document.handoff (Map.find_exn t.handoffs id) in
  { t with search_index = Planning_search_index.set t.search_index document }
;;

let set_search_document t source document =
  let search_index =
    match document with
    | Some document -> Planning_search_index.set t.search_index document
    | None -> Planning_search_index.remove t.search_index source
  in
  { t with search_index }
;;

let index_search_comment t id =
  set_search_document t (Comment id) (Discussion.search_document t.discussion id)
;;

let index_search_fact t ~scope ~key =
  let source =
    Search.Source.Fact { scope = Facts.Scope.target scope; key = Facts.Key.to_string key }
  in
  set_search_document t source (Facts.search_document t.facts ~scope ~key)
;;

let update_search_index t ~previous ~events =
  require
    (previous.search_index_revision = previous.revision)
    Conflict
    "planning metadata search index requires reconciliation before incremental update";
  let t =
    List.fold events ~init:t ~f:(fun t -> function
      | Event.Workspace_updated _ -> index_search_workspace t ~previous
      | Project_put project -> index_search_project t ~previous project.id
      | Milestone_put milestone -> index_search_milestone t ~previous milestone.id
      | Ticket_put ticket -> index_search_ticket t ticket.id
      | Ticket_recovered recovery -> index_search_ticket t recovery.request.ticket_id
      | Handoff_put handoff -> index_search_handoff t handoff.ticket
      | Resource_changed (Published { id; _ } | Metadata_changed { id; _ }) ->
        index_search_resource t id
      | Comment_changed (Create { id; _ } | Revise { id; _ }) -> index_search_comment t id
      | Facts_changed change ->
        index_search_fact
          t
          ~scope:(Facts.Change.scope change)
          ~key:(Facts.Change.key change)
      | Communication_changed _
      | Agent_run_changed _
      | Hierarchy_policy_put _
      | Amendment_changed _
      | Amendment_unchanged _
      | Evidence_changed _
      | Policy_changed _
      | Policy_unchanged _
      | Allocation_empty _
      | Ticket_cold _
      | Settings_changed _
      | Signal_receipt _ -> t)
  in
  { t with search_index_revision = previous.revision + 1 }
;;

let index_search_since t ~previous =
  require
    (Id.Workspace.equal previous.workspace t.workspace
     && previous.revision <= t.revision
     && previous.search_index_revision = previous.revision)
    Conflict
    "metadata index reconciliation requires an indexed workspace ancestor";
  let current = ref { t with search_index = previous.search_index } in
  let reconcile before after ~f =
    Map.symmetric_diff before after ~data_equal:phys_equal
    |> Sequence.iter ~f:(function
      | id, (`Right _ | `Unequal _) -> current := f !current id
      | _, `Left _ -> ())
  in
  if not (phys_equal previous.settings t.settings)
  then current := index_search_workspace !current ~previous;
  reconcile previous.projects t.projects ~f:(fun t id ->
    index_search_project t ~previous id);
  reconcile previous.milestones t.milestones ~f:(fun t id ->
    index_search_milestone t ~previous id);
  reconcile previous.tickets t.tickets ~f:index_search_ticket;
  reconcile previous.handoffs t.handoffs ~f:index_search_handoff;
  reconcile previous.resources t.resources ~f:index_search_resource;
  Discussion.iter_search_changes t.discussion ~previous:previous.discussion ~f:(fun id ->
    current := index_search_comment !current id);
  Facts.iter_search_changes t.facts ~previous:previous.facts ~f:(fun ~scope ~key ->
    current := index_search_fact !current ~scope ~key);
  { !current with search_index_revision = t.revision }
;;

let expected actual expected =
  if not (Int.equal actual expected)
  then
    raise
      (Json.Decode_error
         (Problem.with_details
            (Problem.create
               Conflict
               (sprintf "revision conflict: expected %d, current %d" expected actual))
            (Revision { expected; actual })))
;;

let path t ~from ~target ~parents =
  let rec loop visited = function
    | [] -> None
    | (id, prefix) :: rest ->
      if Id.Ticket.equal id target
      then Some (List.rev (id :: prefix))
      else if Set.mem visited id
      then loop visited rest
      else (
        let ticket = find_ticket t id in
        let next =
          if parents then Option.to_list ticket.parent else ticket.prerequisites
        in
        let rest =
          List.fold next ~init:rest ~f:(fun rest next -> (next, id :: prefix) :: rest)
        in
        loop (Set.add visited id) rest)
  in
  loop Id.Ticket.Set.empty [ from, [] ]
;;

let reachable t ~from ~target ~parents = Option.is_some (path t ~from ~target ~parents)

let check_acyclic t ~from ~target ~parents =
  match path t ~from ~target ~parents with
  | None -> ()
  | Some path ->
    Json.fail
      Dependency_cycle
      ((if parents then "parent cycle: " else "dependency cycle: ")
       ^ String.concat ~sep:" -> " (List.map (target :: path) ~f:Id.Ticket.to_string))
;;

let waived (ticket : Ticket.t) id =
  List.exists ticket.waivers ~f:(fun waiver ->
    Id.Ticket.equal waiver.Waiver.prerequisite id)
;;

let hierarchy_policy t ticket =
  Option.value_map
    (Map.find t.hierarchy_policies ticket)
    ~default:Hierarchy_policy.default
    ~f:Hierarchy_policy.Definition.policy
;;

let hierarchy_graph t =
  Hierarchy_graph.create ~find:(fun id ->
    Option.map (Map.find t.tickets id) ~f:(fun ticket ->
      { Hierarchy_graph.Node.ticket = ticket.Ticket.id
      ; parent = ticket.parent
      ; prerequisites = ticket.prerequisites
      ; waived = List.map ticket.waivers ~f:(fun waiver -> waiver.Waiver.prerequisite)
      ; done_ = Domain_command.Status.equal ticket.status Done
      ; descendant_prerequisites = (hierarchy_policy t id).descendant_prerequisites
      }))
;;

let prerequisite_blockers t (ticket : Ticket.t) =
  Hierarchy_graph.blockers (hierarchy_graph t) ~ticket:ticket.id |> unwrap_domain
;;

let blockers t ticket =
  List.map (prerequisite_blockers t ticket) ~f:(fun blocker ->
    blocker.Hierarchy_graph.Blocker.prerequisite)
;;

let prerequisite_blocker_names t ticket =
  List.map (prerequisite_blockers t ticket) ~f:(fun blocker ->
    match blocker.Hierarchy_graph.Blocker.ancestor with
    | None -> "prerequisite:" ^ Id.Ticket.to_string blocker.prerequisite
    | Some ancestor ->
      "inherited_prerequisite:"
      ^ Id.Ticket.to_string ancestor
      ^ ":"
      ^ Id.Ticket.to_string blocker.prerequisite)
;;

let check_prerequisites t ticket =
  match prerequisite_blocker_names t ticket with
  | [] -> ()
  | blockers ->
    raise
      (Json.Decode_error
         (Problem.with_details
            (Problem.create Blocked "Unfinished direct or inherited prerequisites")
            (Problem.readiness_details
               ~ticket_id:(Id.Ticket.to_string ticket.Ticket.id)
               ~blockers)))
;;

let ownership_view (value : Claim.t) : Planning_ticket_wire.Ownership.t =
  { actor_id = value.actor
  ; run_id = value.run_id
  ; token = value.token
  ; lease = Planning_ticket_wire.Lease.of_domain value.lease
  }
;;

let hold_view (value : Hold.t) : Planning_ticket_wire.Hold.t =
  { actor_id = value.actor; reason = value.reason; timestamp = value.timestamp }
;;

let waiver_view (value : Waiver.t) : Planning_ticket_wire.Waiver.t =
  { prerequisite_ticket_id = value.prerequisite
  ; actor_id = value.actor
  ; reason = value.reason
  ; timestamp = value.timestamp
  }
;;

let reassessment_view (value : Reassessment.t) : Planning_ticket_wire.Reassessment.t =
  { prerequisite_ticket_id = value.prerequisite
  ; reopened_revision = value.reopened_revision
  ; reason = value.reason
  ; actor_id = value.actor
  ; timestamp = value.timestamp
  }
;;

let ticket_view (value : Ticket.t) : Planning_ticket_wire.Ticket.t =
  { ticket_id = value.id
  ; display_key = value.display_key
  ; title = value.title
  ; description = value.description
  ; project_id = value.project
  ; membership_revision = value.membership_revision
  ; parent_ticket_id = value.parent
  ; milestone_id = value.milestone
  ; archived = value.archived
  ; status_id = value.status_id
  ; priority = value.priority
  ; assignee_id = value.assignee
  ; label_ids = value.labels
  ; acceptance_criteria = value.acceptance_criteria
  ; status = value.status
  ; revision = value.revision
  ; hold = Option.map value.hold ~f:hold_view
  ; waivers = List.map value.waivers ~f:waiver_view
  ; prerequisite_ticket_ids = value.prerequisites
  ; related_ticket_ids = value.related
  ; claim = Option.map value.claim ~f:ownership_view
  ; created_order = value.created_order
  ; reopened_token = value.reopened_token
  ; reassessments = List.map value.reassessments ~f:reassessment_view
  ; created_sequence = value.created_sequence
  ; created_at = value.created_at
  ; updated_at = value.updated_at
  ; next_token = value.next_token
  }
;;

let handoff_view (value : Handoff.t) : Planning_ticket_wire.Handoff.t =
  { ticket_id = value.ticket
  ; actor_id = value.actor
  ; summary = value.summary
  ; next_steps = value.next_steps
  ; evidence = value.evidence
  ; revision = value.revision
  ; objective = value.objective
  ; completed = value.completed
  ; decisions = value.decisions
  ; blockers = value.blockers
  ; resource_ids = value.resources
  ; timestamp = value.timestamp
  ; covers_through = value.covers_through
  }
;;

let public_view_json name codec value =
  match Api_codec.encode codec value with
  | Ok value -> value
  | Error problem -> raise (Api_method.Invalid_response (name, problem))
;;

let ownership_view_json value =
  public_view_json
    "planning ownership"
    Planning_ticket_wire.Ownership.codec
    (ownership_view value)
;;

let ticket_view_json value =
  public_view_json "planning ticket" Planning_ticket_wire.Ticket.codec (ticket_view value)
;;

let handoff_view_json value =
  public_view_json
    "planning handoff"
    Planning_ticket_wire.Handoff.codec
    (handoff_view value)
;;

module Acquisition = struct
  module Intent = struct
    type t =
      | Claim
      | Attempt
      | Reassign
    [@@deriving sexp, equal]
  end

  let allocated_tickets t =
    (* Only pool usage depends on the union of claims and active attempts. *)
    if not (Agent_run.has_pools t.agent_runs)
    then Id.Ticket.Set.empty
    else (
      let claimed =
        Map.fold t.tickets ~init:Id.Ticket.Set.empty ~f:(fun ~key ~data ids ->
          if Option.is_some data.Ticket.claim then Set.add ids key else ids)
      in
      Map.fold
        (Agent_run.active_attempts_by_ticket t.agent_runs)
        ~init:claimed
        ~f:(fun ~key ~data:_ ids -> Set.add ids key))
  ;;

  let increment count = if count = Int.max_value then count else count + 1

  let pool_reasons ~allocated_tickets ~(ticket : Ticket.t) candidate =
    if Set.mem allocated_tickets ticket.id
    then []
    else
      List.filter_map candidate.Allocation.Candidate.pools ~f:(fun pool ->
        if pool.Allocation.Pool.active < pool.limit
        then None
        else
          Some
            (Allocation_admission_reason.Pool_full
               { pool = pool.name
               ; used = pool.active
               ; limit = pool.limit
               ; attempted = increment pool.active
               }))
  ;;

  let candidate t ~ticket ~allocated_tickets =
    Agent_run.allocation_candidate
      t.agent_runs
      ~allocated_tickets
      ~ticket:ticket.Ticket.id
      ~priority:ticket.priority
      ~creation_sequence:ticket.created_order
      ~ready:true
      ~available:true
  ;;

  let actor_policy t ticket =
    Option.value_map
      (Agent_run.get_ticket_policy t.agent_runs ticket.Ticket.id)
      ~default:Actor_eligibility.unrestricted
      ~f:(fun policy -> policy.Allocation.Ticket_policy.allowed_actor_ids)
  ;;

  let assess_candidate t ~ticket ~candidate:actor_candidate =
    let allocated_tickets = allocated_tickets t in
    let candidate = candidate t ~ticket ~allocated_tickets in
    let allocation reason = Planning_ticket_wire.Readiness.Reason.Allocation reason in
    (Actor_eligibility.assess
       (actor_policy t ticket)
       ~actor:(Readiness_selector.Candidate.actor actor_candidate)
     |> Option.to_list
     |> List.map ~f:allocation)
    @ List.filter_map candidate.required_capabilities ~f:(fun capability ->
      if
        List.mem
          (Readiness_selector.Candidate.capabilities actor_candidate)
          capability
          ~equal:String.equal
      then None
      else
        Some
          (Planning_ticket_wire.Readiness.Reason.Missing_candidate_capability capability))
    @ List.map (pool_reasons ~allocated_tickets ~ticket candidate) ~f:allocation
  ;;

  type capture =
    { allocated_tickets : Id.Ticket.Set.t
    ; attempt_limits : Allocation.Budget_limit.t list
    }

  let capture t ~run =
    { allocated_tickets = allocated_tickets t
    ; attempt_limits =
        Option.value_map run ~default:[] ~f:(fun run ->
          Agent_run_policy.allocation_limits t.policies run ~runs:t.agent_runs)
    }
  ;;

  let assess_in_capture t capture ~ticket ~actor ~run ~intent =
    let open Allocation_admission_reason in
    let { allocated_tickets; attempt_limits } = capture in
    let candidate = candidate t ~ticket ~allocated_tickets in
    let actor_policy = actor_policy t ticket in
    let constrained =
      Option.is_some (Actor_eligibility.allowed_actors actor_policy)
      || not
           (List.is_empty candidate.required_capabilities && List.is_empty candidate.pools)
    in
    let needs_run = constrained || Intent.equal intent Attempt in
    let registered = Option.bind run ~f:(Agent_run.get_run t.agent_runs) in
    let run_reasons =
      match run, registered with
      | None, _ -> if needs_run then [ Run_required ] else []
      | Some id, None ->
        if needs_run then [ Unregistered_run { run_id = Id.Run.to_string id } ] else []
      | Some id, Some registered ->
        let run_id = Id.Run.to_string id in
        (if Id.Actor.equal registered.actor actor
         then []
         else
           [ Run_actor_mismatch
               { run_id
               ; expected_actor = Id.Actor.to_string registered.actor
               ; actual_actor = Id.Actor.to_string actor
               }
           ])
        @ (if Agent_run.Status.terminal registered.status
           then [ Terminal_run { run_id } ]
           else [])
        @ Option.to_list (Actor_eligibility.assess actor_policy ~actor:registered.actor)
        @ List.filter_map candidate.required_capabilities ~f:(fun capability ->
          if List.mem registered.capabilities capability ~equal:String.equal
          then None
          else Some (Missing_capability { run_id; capability }))
    in
    let pool_reasons = pool_reasons ~allocated_tickets ~ticket candidate in
    let budget_reasons =
      if not (Intent.equal intent Attempt)
      then []
      else
        List.map attempt_limits ~f:(fun exhausted ->
          Budget_exhausted
            { budget =
                (match exhausted.Allocation.Budget_limit.kind with
                 | Attempts -> Total_attempts
                 | Active_attempts -> Active_attempts)
            ; used = exhausted.used
            ; limit = exhausted.limit
            ; attempted = increment exhausted.used
            })
    in
    run_reasons @ pool_reasons @ budget_reasons
  ;;

  let assess t ~ticket ~actor ~run ~intent =
    let capture = capture t ~run:(if Intent.equal intent Attempt then run else None) in
    assess_in_capture t capture ~ticket ~actor ~run ~intent
  ;;

  let ensure t ~ticket ~actor ~run ~intent =
    match assess t ~ticket ~actor ~run ~intent with
    | [] -> Ok ()
    | reasons ->
      let listed = List.take reasons 16 in
      let kind =
        if
          List.exists reasons ~f:(function
            | Allocation_admission_reason.Run_actor_mismatch _ | Terminal_run _ -> true
            | Run_required
            | Unregistered_run _
            | Actor_not_allowed _
            | Missing_capability _
            | Pool_full _
            | Budget_exhausted _ -> false)
        then Problem.Conflict
        else Blocked
      in
      Error
        (Problem.with_details
           (Problem.create kind "Allocation admission rejected")
           (Allocation
              { ticket_id = Id.Ticket.to_string ticket.id
              ; reasons = listed
              ; omitted_reasons = List.length reasons - List.length listed
              }))
  ;;
end

module Eligibility_reason = struct
  type t =
    | Archived_scope
    | Status of Domain_command.Status.t
    | Held of Hold.t
    | Claimed of Claim.t
    | Inherited_prerequisite of
        { ancestor : Id.Ticket.t
        ; prerequisite : Id.Ticket.t
        }
    | Prerequisite of Id.Ticket.t
    | Coordination of Agent_run.Start_blocker.t
    | Coordination_clock_required of Path_scope.t
  [@@deriving sexp]

  let to_json t ~revision =
    let reason kind fields = Json.obj (("kind", Json.string kind) :: fields) in
    match t with
    | Archived_scope -> reason "archived_scope" []
    | Status status ->
      reason "status" [ "category", Domain_command.Status.jsonaf_of_t status ]
    | Held hold -> reason "hold" [ "details", Hold.jsonaf_of_t hold ]
    | Claimed claim ->
      reason
        "claimed"
        [ "details", Claim.jsonaf_of_t claim; "revision", Json.int revision ]
    | Inherited_prerequisite { ancestor; prerequisite } ->
      reason
        "inherited_prerequisite"
        [ "ancestor_ticket_id", Id.Ticket.jsonaf_of_t ancestor
        ; "prerequisite_ticket_id", Id.Ticket.jsonaf_of_t prerequisite
        ]
    | Prerequisite id -> reason "prerequisite" [ "ticket_id", Id.Ticket.jsonaf_of_t id ]
    | Coordination blocker -> Agent_run.Start_blocker.to_json blocker
    | Coordination_clock_required target ->
      reason "observation_time_required" [ "target", Path_scope.jsonaf_of_t target ]
  ;;
end

let eligibility_reasons ?run ?now_unix_ms t (ticket : Ticket.t) =
  (if active_scope t ticket then [] else [ Eligibility_reason.Archived_scope ])
  @ (if Domain_command.Status.equal ticket.status Todo
     then []
     else [ Eligibility_reason.Status ticket.status ])
  @ (Option.to_list ticket.hold |> List.map ~f:(fun hold -> Eligibility_reason.Held hold))
  @ (Option.to_list ticket.claim
     |> List.map ~f:(fun claim -> Eligibility_reason.Claimed claim))
  @ List.map (prerequisite_blockers t ticket) ~f:(fun blocker ->
    match blocker.Hierarchy_graph.Blocker.ancestor with
    | None -> Eligibility_reason.Prerequisite blocker.prerequisite
    | Some ancestor ->
      Inherited_prerequisite { ancestor; prerequisite = blocker.prerequisite })
  @
  let run =
    match run with
    | Some _ -> run
    | None -> Option.bind ticket.claim ~f:(fun c -> c.Claim.run_id)
  in
  let clock_needed =
    if Option.is_some now_unix_ms
    then []
    else Agent_run.start_clock_required t.agent_runs ~ticket:ticket.id ~run
  in
  let blockers =
    Agent_run.start_blockers
      t.agent_runs
      ~ticket:ticket.id
      ~run
      ~now_unix_ms:(Option.value now_unix_ms ~default:0L)
  in
  let blockers =
    if Option.is_some now_unix_ms
    then blockers
    else
      List.filter blockers ~f:(function
        | Agent_run.Start_blocker.Expired_required_ownership _ -> false
        | Run_required _ | Path_conflict _ | Ownership_mode _ | External_condition _ ->
          true)
  in
  List.map blockers ~f:(fun b -> Eligibility_reason.Coordination b)
  @ List.map clock_needed ~f:(fun t -> Eligibility_reason.Coordination_clock_required t)
;;

let ready ?run ?now_unix_ms t ticket =
  List.is_empty (eligibility_reasons ?run ?now_unix_ms t ticket)
;;

let compare_ready a b =
  let rank priority = if priority = 0 then 5 else priority in
  match Int.compare (rank a.Ticket.priority) (rank b.Ticket.priority) with
  | 0 ->
    (match Int.compare a.created_order b.created_order with
     | 0 -> Id.Ticket.compare a.id b.id
     | order -> order)
  | order -> order
;;

let sort_ready tickets = List.sort tickets ~compare:compare_ready

let put_ticket t (ticket : Ticket.t) =
  let previous = Option.bind (Map.find t.tickets ticket.id) ~f:(fun old -> old.parent) in
  let children_by_parent =
    if Option.equal Id.Ticket.equal previous ticket.parent
    then t.children_by_parent
    else (
      let removed =
        Option.value_map previous ~default:t.children_by_parent ~f:(fun parent ->
          Map.change
            t.children_by_parent
            parent
            ~f:
              (Option.bind ~f:(fun ids ->
                 let remaining = Set.remove ids ticket.id in
                 Option.some_if (not (Set.is_empty remaining)) remaining)))
      in
      Option.value_map ticket.parent ~default:removed ~f:(fun parent ->
        Map.update removed parent ~f:(fun ids ->
          Set.add (Option.value ids ~default:Id.Ticket.Set.empty) ticket.id)))
  in
  let cold_tickets =
    if terminal_ticket ticket then t.cold_tickets else Set.remove t.cold_tickets ticket.id
  in
  { t with
    tickets = Map.set t.tickets ~key:ticket.id ~data:ticket
  ; cold_tickets
  ; children_by_parent
  }
;;

let children t parent =
  Option.value_map (Map.find t.children_by_parent parent) ~default:[] ~f:(fun ids ->
    List.map (Set.to_list ids) ~f:(find_ticket t))
;;

let unfinished_children t (ticket : Ticket.t) =
  children t ticket.id
  |> List.filter ~f:(fun child ->
    not
      (Hierarchy_policy.Child_completion.satisfied
         (hierarchy_policy t ticket.id).child_completion
         ~status:child.status))
;;

let completion_problem t (ticket : Ticket.t) =
  Json.decode (fun () ->
    if not (Domain_command.Status.equal ticket.status Done)
    then check_amendments_complete t ticket;
    (match
       Evidence.ensure_can_complete
         t.evidence
         ~ticket_context:(evidence_ticket_context t)
         ~ticket:ticket.id
     with
     | Ok () -> ()
     | Error error -> raise (Json.Decode_error error));
    require (Option.is_none ticket.hold) Blocked "explicit hold";
    require (List.is_empty (blockers t ticket)) Blocked "unfinished prerequisites";
    require
      (List.is_empty (unfinished_children t ticket))
      Blocked
      "unfinished child tickets")
;;

let completion_view t (ticket : Ticket.t) : Planning_ticket_wire.Completion.t =
  let problem = completion_problem t ticket in
  let policy =
    match
      Evidence.effective_policy
        t.evidence
        ~ticket_context:(evidence_ticket_context t)
        ~ticket:ticket.id
    with
    | Ok policy -> policy
    | Error problem -> raise (Json.Decode_error problem)
  in
  let policy_result =
    Evidence.ensure_can_complete
      t.evidence
      ~ticket_context:(evidence_ticket_context t)
      ~ticket:ticket.id
  in
  let blocked_prerequisite_ids = blockers t ticket in
  let unfinished_child_ids =
    List.map (unfinished_children t ticket) ~f:(fun child -> child.Ticket.id)
  in
  let check kind passed : Planning_ticket_wire.Completion.Check.t = { kind; passed } in
  { can_complete = Result.is_ok problem
  ; checks =
      [ check Hold (Option.is_none ticket.hold)
      ; check Prerequisites (List.is_empty blocked_prerequisite_ids)
      ; check Children (List.is_empty unfinished_child_ids)
      ; check
          Amendment_acknowledgements
          (Domain_command.Status.equal ticket.status Done
           || Result.is_ok (Json.decode (fun () -> check_amendments_complete t ticket)))
      ; check Configured_policy (Result.is_ok policy_result)
      ]
  ; policy
  ; blocked_prerequisite_count = List.length blocked_prerequisite_ids
  ; unfinished_child_count = List.length unfinished_child_ids
  ; blocked_prerequisite_ids
  ; unfinished_child_ids
  ; problem =
      (match problem with
       | Ok () -> None
       | Error problem -> Some problem)
  }
;;

module Allocation_capture = struct
  type state = t

  module Entry = struct
    type t =
      { ticket : Ticket.t
      ; graph_reasons : Eligibility_reason.t list
      ; allocation_reasons : Allocation_admission_reason.t list
      ; parent_filtered : bool
      }

    let eligible t =
      List.is_empty t.graph_reasons
      && List.is_empty t.allocation_reasons
      && not t.parent_filtered
    ;;
  end

  type t =
    { revision : int
    ; entries : Entry.t list
    ; limits : Allocation.Budget_limit.t list
    }

  let entries t = t.entries

  let eligible_tickets t =
    List.filter_map t.entries ~f:(fun e ->
      if Entry.eligible e then Some e.ticket else None)
    |> sort_ready
  ;;

  let registered state run =
    match Agent_run.get_run state.agent_runs run with
    | Some record -> record
    | None -> Json.fail Not_found "run is not registered"
  ;;

  let scope state ~run ~project =
    let registered = registered state run in
    Option.iter project ~f:(fun id -> ignore (find_project state id : Project.t));
    registered, Acquisition.capture state ~run:(Some run)
  ;;

  let in_project (ticket : Ticket.t) project =
    Option.for_all project ~f:(fun id ->
      Option.exists ticket.project ~f:(Id.Project.equal id))
  ;;

  let assess_entry state ~allocation ~registered ~leaf_only ~now_unix_ms ticket =
    let allocation_reasons =
      List.concat_map [ Acquisition.Intent.Claim; Attempt ] ~f:(fun intent ->
        Acquisition.assess_in_capture
          state
          allocation
          ~ticket
          ~actor:registered.Agent_run.Record.actor
          ~run:(Some registered.id)
          ~intent)
      |> List.fold ~init:[] ~f:(fun retained reason ->
        if List.mem retained reason ~equal:Allocation_admission_reason.equal
        then retained
        else retained @ [ reason ])
    in
    { Entry.ticket
    ; graph_reasons = eligibility_reasons ~run:registered.id ?now_unix_ms state ticket
    ; allocation_reasons
    ; parent_filtered =
        leaf_only && not (List.is_empty (unfinished_children state ticket))
    }
  ;;

  let assess_ticket state ~run ~now_unix_ms ticket =
    Json.decode (fun () ->
      let registered = registered state run in
      assess_entry
        state
        ~allocation:(Acquisition.capture state ~run:(Some run))
        ~registered
        ~leaf_only:false
        ~now_unix_ms
        ticket)
  ;;

  let create state ~run ~project ~leaf_only ~now_unix_ms =
    Json.decode (fun () ->
      let registered, allocation = scope state ~run ~project in
      let entries =
        Map.data state.tickets
        |> List.filter ~f:(fun ticket -> in_project ticket project)
        |> List.map
             ~f:(assess_entry state ~allocation ~registered ~leaf_only ~now_unix_ms)
      in
      { revision = state.revision; entries; limits = allocation.attempt_limits })
  ;;

  let select state ~run ~project ~leaf_only ~now_unix_ms =
    Json.decode (fun () ->
      let registered, allocation = scope state ~run ~project in
      Map.fold state.tickets ~init:None ~f:(fun ~key:_ ~data:(ticket : Ticket.t) best ->
        (* A non-Todo ticket always has a graph exclusion. *)
        if
          Domain_command.Status.equal ticket.status Todo
          && in_project ticket project
          && Option.for_all best ~f:(fun current -> compare_ready ticket current < 0)
          && Entry.eligible
               (assess_entry state ~allocation ~registered ~leaf_only ~now_unix_ms ticket)
        then Some ticket
        else best))
  ;;

  let explanation t =
    let candidates =
      List.map t.entries ~f:(fun entry ->
        let open Allocation.Explanation.Exclusion in
        let graph =
          List.map entry.Entry.graph_reasons ~f:(function
            | Eligibility_reason.Archived_scope -> Archived
            | Status Done -> Completed
            | Status Canceled -> Canceled
            | Claimed _ -> Claimed
            | Status (Backlog | Todo | In_progress)
            | Held _
            | Prerequisite _
            | Inherited_prerequisite _
            | Coordination _
            | Coordination_clock_required _ -> Blocked)
        in
        let allocation =
          List.filter_map entry.allocation_reasons ~f:(function
            | Allocation_admission_reason.Terminal_run _ -> Some Run_terminal
            | Actor_not_allowed _ -> Some Actor_not_allowed
            | Missing_capability _ -> Some Missing_capability
            | Pool_full _ -> Some Pool_full
            | Budget_exhausted _ -> None
            | Run_required | Unregistered_run _ | Run_actor_mismatch _ -> Some Blocked)
        in
        { Allocation.Explanation.Candidate.ticket = entry.ticket.id
        ; exclusions =
            (graph
             @ allocation
             @ if entry.parent_filtered then [ Parent_filtered ] else [])
        })
    in
    Allocation.Explanation.create
      ~captured_workspace_revision:t.revision
      ~candidates
      ~limits:t.limits
  ;;
end

let completion_readiness t ticket =
  public_view_json
    "planning completion readiness"
    Planning_ticket_wire.Completion.codec
    (completion_view t ticket)
;;

let check_complete t ticket =
  match completion_problem t ticket with
  | Ok () -> ()
  | Error p ->
    let p =
      if Problem.equal_kind p.kind Blocked
      then (
        let completion = completion_view t ticket in
        let blockers =
          List.concat_map completion.checks ~f:(fun check ->
            if check.passed
            then []
            else (
              match check.kind with
              | Hold -> [ "hold" ]
              | Prerequisites -> prerequisite_blocker_names t ticket
              | Children ->
                List.map completion.unfinished_child_ids ~f:(fun id ->
                  "child:" ^ Id.Ticket.to_string id)
              | Amendment_acknowledgements ->
                [ "amendment_acknowledgements; inspect ticket.context and \
                   ticket.amendment.list"
                ]
              | Configured_policy -> [ "configured_policy; inspect ticket.readiness" ]))
        in
        Problem.with_details
          p
          (Problem.readiness_details ~ticket_id:(Id.Ticket.to_string ticket.id) ~blockers))
      else p
    in
    raise (Json.Decode_error p)
;;

let candidate_requires_paths t (ticket : Ticket.t) =
  Option.value_map
    (Agent_run.get_ticket_paths t.agent_runs ticket.id)
    ~default:false
    ~f:(fun policy ->
      policy.require_reservations && not (List.is_empty policy.declarations))
;;

let readiness_assessment t ~selector ~tickets =
  match selector with
  | Readiness_selector.Graph -> Readiness_selector.Assessment.graph
  | Run _ -> Readiness_selector.Assessment.run
  | Candidate _ ->
    Readiness_selector.Assessment.candidate
      ~required_paths:(List.exists tickets ~f:(candidate_requires_paths t))
;;

let candidate_graph_reasons t ?now_unix_ms ticket =
  eligibility_reasons ?now_unix_ms t ticket
  |> List.filter ~f:(function
    | Eligibility_reason.Coordination
        ( Run_required _
        | Path_conflict _
        | Expired_required_ownership _
        | Ownership_mode _ )
    | Coordination_clock_required _ -> false
    | Archived_scope
    | Status _
    | Held _
    | Claimed _
    | Inherited_prerequisite _
    | Prerequisite _
    | Coordination (External_condition _) -> true)
;;

let candidate_ready t ~candidate ?now_unix_ms ticket =
  List.is_empty (candidate_graph_reasons t ?now_unix_ms ticket)
  && List.is_empty (Acquisition.assess_candidate t ~ticket ~candidate)
;;

let readiness_view ?run ?candidate ?now_unix_ms t (ticket : Ticket.t)
  : Planning_ticket_wire.Readiness.t
  =
  let reason : Eligibility_reason.t -> Planning_ticket_wire.Readiness.Reason.t = function
    | Archived_scope -> Archived_scope
    | Status value -> Status value
    | Held value -> Hold (hold_view value)
    | Claimed value ->
      Claimed { details = ownership_view value; revision = ticket.revision }
    | Inherited_prerequisite { ancestor; prerequisite } ->
      Inherited_prerequisite { ancestor; prerequisite }
    | Prerequisite value -> Prerequisite value
    | Coordination value -> Coordination value
    | Coordination_clock_required value -> Observation_time_required value
  in
  let selector =
    match run, candidate with
    | None, None -> Readiness_selector.Graph
    | Some run, None -> Run run
    | None, Some candidate -> Candidate candidate
    | Some _, Some _ -> Json.fail Invalid_argument "conflicting readiness selectors"
  in
  let graph_reasons =
    match candidate with
    | None -> eligibility_reasons ?run ?now_unix_ms t ticket
    | Some _ -> candidate_graph_reasons t ?now_unix_ms ticket
  in
  let reasons = List.map graph_reasons ~f:reason in
  let allocation_reasons =
    Option.value_map run ~default:[] ~f:(fun run ->
      let entry =
        match Allocation_capture.assess_ticket t ~run ~now_unix_ms ticket with
        | Ok entry -> entry
        | Error problem -> raise (Json.Decode_error problem)
      in
      List.map entry.allocation_reasons ~f:(fun reason ->
        Planning_ticket_wire.Readiness.Reason.Allocation reason))
  in
  let candidate_reasons =
    Option.value_map candidate ~default:[] ~f:(fun candidate ->
      Acquisition.assess_candidate t ~ticket ~candidate)
  in
  let reasons = reasons @ allocation_reasons @ candidate_reasons in
  { ready = List.is_empty reasons
  ; assessment = readiness_assessment t ~selector ~tickets:[ ticket ]
  ; reasons
  ; reason_count = List.length reasons
  ; reassessments = List.map ticket.reassessments ~f:reassessment_view
  ; completion = completion_view t ticket
  }
;;

let readiness ?run ?now_unix_ms t (ticket : Ticket.t) =
  let reasons = eligibility_reasons ?run ?now_unix_ms t ticket in
  Json.obj
    [ ("ready", if List.is_empty reasons then `True else `False)
    ; ( "reasons"
      , `Array
          (List.map reasons ~f:(fun reason ->
             Eligibility_reason.to_json reason ~revision:ticket.revision)) )
    ; "reason_count", Json.int (List.length reasons)
    ; "reassessments", `Array (List.map ticket.reassessments ~f:Reassessment.jsonaf_of_t)
    ; "completion", completion_readiness t ticket
    ]
;;

let project_completion t (project : Project.t) =
  let belongs (ticket : Ticket.t) =
    Option.equal Id.Project.equal ticket.project (Some project.id)
  in
  let members = Map.data t.tickets |> List.filter ~f:belongs in
  let tickets =
    List.map members ~f:(fun ticket ->
      { Project_completion.Ticket.id = ticket.id
      ; status = ticket.status
      ; archived = ticket.archived
      ; claimed = Option.is_some ticket.claim
      ; active_attempts =
          Agent_run.attempts_for_ticket t.agent_runs ticket.id
          |> List.filter_map ~f:(fun attempt ->
            if Attempt.State.terminal attempt.Attempt.state then None else Some attempt.id)
      ; completion_problem =
          (if Domain_command.Status.equal ticket.status Done
           then Result.error (completion_problem t ticket)
           else None)
      })
  in
  let milestones =
    Map.data t.milestones
    |> List.filter_map ~f:(fun milestone ->
      if Id.Project.equal milestone.Milestone.project project.id
      then
        Some
          { Project_completion.Milestone.id = milestone.id
          ; status = milestone.status
          ; archived = milestone.archived
          }
      else None)
  in
  let target_belongs = function
    | Entity_ref.Project id -> Id.Project.equal id project.id
    | Ticket id -> belongs (find_ticket t id)
    | Milestone id -> Id.Project.equal (find_milestone t id).project project.id
    | Workspace | Resource _ -> false
  in
  let open_requests =
    Communication.requests t.communication
    |> List.count ~f:(fun request ->
      Communication.Request.Status.equal request.status Open
      &&
      let thread =
        Communication.get_thread t.communication request.thread |> Option.value_exn
      in
      List.exists thread.links ~f:target_belongs
      || target_belongs
           (Communication.thread_target t.communication thread.id |> unwrap_domain))
  in
  Project_completion.create
    ~project:project.id
    ~project_revision:project.revision
    ~workspace_revision:t.revision
    ~status:project.status
    ~tickets
    ~milestones
    ~open_requests
  |> unwrap_domain
;;

let check_project_complete t project =
  Project_completion.ensure_can_complete (project_completion t project) |> unwrap_domain
;;

let check_claim (ticket : Ticket.t) ~actor ~run ~token =
  match ticket.claim with
  | Some claim
    when Id.Actor.equal claim.actor actor
         && Option.equal Id.Run.equal claim.run_id run
         && Int.equal claim.token token -> ()
  | claim ->
    let ownership, message =
      match claim with
      | None -> Problem.Details.Claim.Unclaimed, "ticket has no current claim"
      | Some claim ->
        let field, message =
          if not (Id.Actor.equal claim.actor actor)
          then Problem.Details.Claim.Field.Actor, "claim belongs to another actor"
          else if not (Option.equal Id.Run.equal claim.run_id run)
          then
            ( Run
            , match claim.run_id with
              | Some id -> "claim requires run_id=" ^ Id.Run.to_string id
              | None -> "claim has no run attribution; omit run_id" )
          else Token, "claim token is stale; recover your own saved claim receipt"
        in
        ( Problem.Details.Claim.Mismatch
            { field
            ; actor_id = Id.Actor.to_string claim.actor
            ; run_id = Option.map claim.run_id ~f:Id.Run.to_string
            }
        , message )
    in
    raise
      (Json.Decode_error
         (Problem.with_details
            (Problem.create Stale_claim message)
            (Claim { ticket_id = Id.Ticket.to_string ticket.id; ownership })))
;;

let validate_active_attempt_owner t (attempt : Attempt.t) ~actor ~run =
  let attributed_run =
    match run with
    | Some run -> run
    | None -> Json.fail Stale_claim "attempt mutation requires run attribution"
  in
  (match
     Agent_run.validate_attempt_owner
       t.agent_runs
       attempt.id
       ~actor
       ~run:attributed_run
       ~ticket:attempt.ticket
       ~token:attempt.token
   with
   | Ok () -> ()
   | Error error -> raise (Json.Decode_error error));
  check_claim (find_ticket t attempt.ticket) ~actor ~run ~token:attempt.token
;;

let bounded value max_bytes =
  require (String.length value <= max_bytes) Invalid_argument "text exceeds byte limit"
;;

let valid_title value =
  bounded value 512;
  require (not (String.is_empty (String.strip value))) Invalid_argument "empty title"
;;

let validate_targets t targets =
  Json.decode (fun () -> List.iter targets ~f:(validate_target t))
;;

let history_event_references t =
  Evidence.event_references t.evidence
  @ Agent_run.event_references t.agent_runs
  @ Ticket_recovery.event_references (Map.data t.ticket_recoveries)
;;

let ticket_is_terminal t id = Option.exists (Map.find t.tickets id) ~f:terminal_ticket

let validate_history t ~session_exists ~event_exists =
  Json.decode (fun () ->
    List.iter (Agent_run.session_references t.agent_runs) ~f:(fun id ->
      require (session_exists id) Not_found "run/attempt session reference not found");
    List.iter (history_event_references t) ~f:(fun ref_ ->
      require (event_exists ref_) Not_found "pinned session event reference not found"))
;;

let resource_version_exists t id ~revision =
  Result.is_ok
    (Json.decode (fun () ->
       ignore
         (Resource.get_version
            (match Map.find t.resources id with
             | Some r -> r
             | None -> Json.fail Not_found "resource not found")
            ~revision:(Some revision)
          : Resource.Version.t)))
;;

let validation_bool result ~default =
  match result with
  | Ok value -> value
  | Error _ -> default
;;

let evidence_pin_exists t pin =
  Evidence.pin_internal_exists t.evidence pin
  && (function
       | Evidence.Pin.Resource p ->
         validation_bool
           (Json.decode (fun () ->
              let r =
                match Map.find t.resources p.id with
                | Some r -> r
                | None -> Json.fail Not_found "resource not found"
              in
              let version = Resource.get_version r ~revision:(Some p.revision) in
              String.equal version.digest p.digest))
           ~default:false
       | Comment { id; revision } ->
         validation_bool
           (Json.decode (fun () ->
              List.exists (Discussion.history t.discussion id) ~f:(fun json ->
                Int.equal (Json.integer (Json.field json "revision")) revision)))
           ~default:false
       | Amendment { id; revision } ->
         Option.is_some (Ticket_amendment.get t.amendments { id; revision })
       | Event _ | Commit _ | Checksum _ | Contract _ | Decision _ -> true)
       pin
;;

let resource_admission_bytes resources =
  let sizes =
    Map.fold resources ~init:String.Map.empty ~f:(fun ~key:_ ~data:resource sizes ->
      List.fold resource.Resource.versions ~init:sizes ~f:(fun sizes version ->
        let size = Option.value version.Resource.Version.size_bytes ~default:65_536 in
        Map.update sizes version.digest ~f:(function
          | None -> size
          | Some old -> Int.max old size)))
  in
  Map.fold sizes ~init:0 ~f:(fun ~key:_ ~data:size total -> total + size)
;;

let validate_initial_instance t (instance : Workflow_template.Instance.t) =
  List.iter instance.tickets ~f:(fun node ->
    let ticket = find_ticket t node.Workflow_template.Planned_ticket.ticket in
    require
      (String.equal ticket.title node.title
       && String.equal ticket.description node.description
       && Option.equal Id.Project.equal ticket.project instance.bindings.project
       && Option.equal Id.Milestone.equal ticket.milestone instance.bindings.milestone
       && Option.equal Id.Ticket.equal ticket.parent node.parent
       && List.equal
            Id.Ticket.equal
            (List.dedup_and_sort ticket.prerequisites ~compare:Id.Ticket.compare)
            (List.dedup_and_sort node.dependencies ~compare:Id.Ticket.compare))
      Conflict
      "instance ticket graph or placement differs from plan";
    let allocation = Agent_run.get_ticket_policy t.agent_runs node.ticket in
    let gated =
      (not (List.is_empty node.capabilities))
      || Option.is_some (Actor_eligibility.allowed_actors node.allowed_actor_ids)
    in
    require
      (match allocation with
       | None -> not gated
       | Some policy ->
         List.equal
           String.equal
           (List.sort policy.required_capabilities ~compare:String.compare)
           (List.sort node.capabilities ~compare:String.compare)
         && List.is_empty policy.pools
         && Actor_eligibility.equal policy.allowed_actor_ids node.allowed_actor_ids)
      Conflict
      "instance allocation policy differs from plan";
    let review =
      List.find (Evidence.current_policies t.evidence) ~f:(fun policy ->
        Id.Ticket.equal policy.Evidence.Policy.ticket node.ticket)
    in
    let gated = (not (List.is_empty node.reviewers)) || node.separate_actor in
    require
      (match review with
       | None -> not gated
       | Some policy ->
         Bool.equal policy.enabled gated
         && Bool.equal policy.separate_actor node.separate_actor
         && List.is_empty policy.validators
         && List.equal
              Acceptance_policy.Requirement.equal
              (List.sort policy.reviewers ~compare:Acceptance_policy.Requirement.compare)
              (List.sort node.reviewers ~compare:Acceptance_policy.Requirement.compare))
      Conflict
      "instance local review policy differs from plan")
;;

let ticket_changes_for_validation ~previous t =
  let done_ (ticket : Ticket.t) = Domain_command.Status.equal ticket.status Done in
  let waiver_targets_equal (left : Waiver.t) (right : Waiver.t) =
    Id.Ticket.equal left.prerequisite right.prerequisite
  in
  (* Unchanged tickets can refer back to a changed one. Reuse their checks only
     when their references, visibility guarantees and graph edges still hold.
     An isolated addition cannot be referenced by an already valid predecessor. *)
  if
    t.revision < previous.revision
    || (not
          (phys_equal t.settings previous.settings
           && phys_equal t.workflow previous.workflow
           && phys_equal t.projects previous.projects
           && phys_equal t.milestones previous.milestones
           && phys_equal t.hierarchy_policies previous.hierarchy_policies))
    || not
         (Sequence.for_all
            (Map.symmetric_diff
               previous.ticket_keys
               t.ticket_keys
               ~data_equal:Id.Ticket.equal)
            ~f:(function
            | _, `Right _ -> true
            | _, (`Left _ | `Unequal _) -> false))
  then None
  else (
    let changes =
      Map.symmetric_diff previous.tickets t.tickets ~data_equal:phys_equal
      |> Sequence.to_list
    in
    if
      List.for_all changes ~f:(function
        | _, `Left _ -> false
        | id, `Right ticket ->
          Id.Ticket.equal id ticket.id
          && Option.is_none ticket.parent
          && List.is_empty ticket.prerequisites
          && List.is_empty ticket.waivers
          && List.is_empty ticket.related
        | _, `Unequal (before, after) ->
          Id.Ticket.equal before.id after.id
          && Option.equal Id.Project.equal before.project after.project
          && Option.equal Id.Milestone.equal before.milestone after.milestone
          && Option.equal Id.Ticket.equal before.parent after.parent
          && List.equal Id.Ticket.equal before.prerequisites after.prerequisites
          && List.equal waiver_targets_equal before.waivers after.waivers
          && List.equal Id.Ticket.equal before.related after.related
          && Bool.equal before.archived after.archived
          && ((not (done_ before)) || done_ after))
    then
      Some
        (List.filter_map changes ~f:(function
           | _, `Left _ -> None
           | _, (`Right ticket | `Unequal (_, ticket)) -> Some ticket))
    else None)
;;

let validate_projection ?(replay = false) ?previous ~ticket_changes t =
  let capacity limit ~used ~attempted =
    Admission.check ~replay t.capacity limit ~used ~attempted ~kind:Invalid_argument
    |> unwrap_domain
  in
  let previous_used f = Option.value_map previous ~default:0 ~f in
  Option.iter previous ~f:(fun previous ->
    List.iter (Agent_run_policy.instances t.policies) ~f:(fun instance ->
      if Option.is_none (Agent_run_policy.get_instance previous.policies instance.id)
      then validate_initial_instance t instance));
  Map.iteri t.hierarchy_policies ~f:(fun ~key ~data:definition ->
    ignore (find_ticket t key : Ticket.t);
    require
      (Id.Ticket.equal key (Hierarchy_policy.Definition.ticket definition))
      Corrupt_store
      "Hierarchy policy key differs");
  Map.iter t.ticket_recoveries ~f:(fun recovery ->
    require
      (Map.mem t.tickets recovery.Ticket_recovery.request.ticket_id)
      Not_found
      "Recovery ticket missing";
    List.iter recovery.request.evidence ~f:(fun pin ->
      require (evidence_pin_exists t pin) Not_found "Recovery evidence missing"));
  (match
     Agent_run_policy.validate_references
       t.policies
       ~resource_version:(fun id ~revision ->
         Json.decode (fun () ->
           let fail path expected message =
             raise
               (Json.Decode_error
                  (Problem.create Not_found message
                   |> fun problem ->
                   Problem.with_details
                     problem
                     (Field
                        { path = [ path ]
                        ; expected
                        ; suggestion =
                            Some
                              "Use template.publish to publish the canonical \
                               specification before registration."
                        })))
           in
           let resource =
             match Map.find t.resources id with
             | Some resource -> resource
             | None ->
               fail
                 "template_id"
                 "published template resource"
                 "template resource is missing"
           in
           match
             List.find resource.Resource.versions ~f:(fun version ->
               Int.equal version.Resource.Version.revision revision)
           with
           | Some version -> version.digest
           | None ->
             fail
               "template_revision"
               "retained immutable template content version"
               "template content version is missing"))
       ~run_exists:(fun id -> Option.is_some (Agent_run.get_run t.agent_runs id))
       ~attempt_exists:(fun id -> Option.is_some (Agent_run.get_attempt t.agent_runs id))
       ~ticket_exists:(Map.mem t.tickets)
   with
   | Ok () -> ()
   | Error error -> raise (Json.Decode_error error));
  let validate_run_references =
    match previous, ticket_changes with
    | Some previous, Some _
      when phys_equal previous.resources t.resources
           && phys_equal previous.handoffs t.handoffs ->
      Agent_run.validate_reference_successor t.agent_runs ~previous:previous.agent_runs
    | _ -> Agent_run.validate_references t.agent_runs
  in
  (match
     validate_run_references
       ~ticket_exists:(Map.mem t.tickets)
       ~session_exists:(fun _ -> true)
       ~resource_version_exists:(resource_version_exists t)
       ~handoff_exists:(fun id ~revision ->
         revision > 0
         && Option.value_map (Map.find t.handoffs id) ~default:false ~f:(fun h ->
           h.Handoff.revision >= revision))
   with
   | Ok () -> ()
   | Error error -> raise (Json.Decode_error error));
  (match
     Agent_run.validate_claim_borrowers t.agent_runs ~claim_exists:(fun borrower ->
       Option.value_map
         (Map.find t.tickets borrower.Reservation.Claim.ticket)
         ~default:false
         ~f:(fun ticket ->
           Option.value_map ticket.claim ~default:false ~f:(fun claim ->
             Int.equal claim.token borrower.token
             && Id.Actor.equal claim.actor borrower.actor
             && Option.equal Id.Run.equal claim.run_id (Some borrower.run))))
   with
   | Ok () -> ()
   | Error error -> raise (Json.Decode_error error));
  (match
     Agent_run.validate_coordination_references
       t.agent_runs
       ~ticket_exists:(Map.mem t.tickets)
       ~pin_exists:(evidence_pin_exists t)
   with
   | Ok () -> ()
   | Error error -> raise (Json.Decode_error error));
  (match
     Ticket_amendment.validate_references
       t.amendments
       ~ticket_exists:(Map.mem t.tickets)
       ~resource_digest:(fun id ~revision ->
         Result.ok
           (Json.decode (fun () ->
              match Map.find t.resources id with
              | None -> Json.fail Not_found "amendment resource missing"
              | Some resource ->
                (Resource.get_version resource ~revision:(Some revision)).digest)))
   with
   | Ok () -> ()
   | Error error -> raise (Json.Decode_error error));
  (match
     Evidence.validate_references
       t.evidence
       ~attempt:(Agent_run.get_attempt t.agent_runs)
       ~entity_exists:(fun target ->
         Result.is_ok (Json.decode (fun () -> validate_target t target)))
       ~review_request_exists:(fun id ->
         Option.is_some (Communication.get_request t.communication id))
       ~pin_exists:(evidence_pin_exists t)
   with
   | Ok () -> ()
   | Error error -> raise (Json.Decode_error error));
  (match
     Facts.validate_targets t.facts ~exists:(fun target ->
       Result.is_ok (Json.decode (fun () -> validate_target t target)))
   with
   | Ok () -> ()
   | Error error -> raise (Json.Decode_error error));
  (match
     Communication.validate_references
       t.communication
       ~entity_exists:(fun target ->
         Result.is_ok (Json.decode (fun () -> validate_target t target)))
       ~discussion:t.discussion
   with
   | Ok () -> ()
   | Error error -> raise (Json.Decode_error error));
  let validate_active_attempts ~key ~data =
    let ticket = find_ticket t key in
    List.iter data ~f:(fun a ->
      let owner =
        match Agent_run.get_run t.agent_runs a.Attempt.run with
        | Some r -> r
        | None -> Json.fail Not_found "attempt run not found"
      in
      require
        (not (Agent_run.Status.terminal owner.status))
        Conflict
        "terminal run retains an active attempt";
      check_claim ticket ~actor:owner.actor ~run:(Some a.run) ~token:a.token)
  in
  let active = Agent_run.active_attempts_by_ticket t.agent_runs in
  (match previous, ticket_changes with
   | Some before, Some changed when phys_equal before.agent_runs t.agent_runs ->
     List.iter changed ~f:(fun (ticket : Ticket.t) ->
       Option.iter (Map.find active ticket.id) ~f:(fun data ->
         validate_active_attempts ~key:ticket.id ~data))
   | Some before, Some changed
     when Agent_run.preserves_active_owner_runs t.agent_runs ~previous:before.agent_runs
     ->
     (* Every unchanged attempt still has the same live owner. Only the ticket
        or the nonterminal attempt list can invalidate its previous check. *)
     let changed_owners =
       List.fold changed ~init:Id.Ticket.Set.empty ~f:(fun keys (ticket : Ticket.t) ->
         if Map.mem active ticket.id then Set.add keys ticket.id else keys)
     in
     let changed_owners =
       Map.fold_symmetric_diff
         (Agent_run.active_attempts_by_ticket before.agent_runs)
         active
         ~data_equal:phys_equal
         ~init:changed_owners
         ~f:(fun keys -> function
         | _, `Left _ -> keys
         | key, (`Right _ | `Unequal _) -> Set.add keys key)
     in
     Set.iter changed_owners ~f:(fun key ->
       validate_active_attempts ~key ~data:(Map.find_exn active key))
   | _ -> Map.iteri active ~f:validate_active_attempts);
  valid_title t.name;
  Option.iter t.settings.name ~f:valid_title;
  (* A validated ticket delta preserves ticket IDs and both project and
     milestone maps. With unchanged resources all old entity targets still exist. *)
  (match previous, ticket_changes with
   | Some before, Some _ when phys_equal t.resources before.resources ->
     Discussion.iter_added_targets
       t.discussion
       ~previous:before.discussion
       ~f:(validate_target t)
   | _ -> List.iter (Discussion.targets t.discussion) ~f:(validate_target t));
  bounded t.settings.description 65_536;
  bounded t.settings.instructions 65_536;
  bounded t.settings.summary 65_536;
  require
    (Map.length t.tickets <= Admission.Limit.ceiling Tickets)
    Corrupt_store
    "retained ticket count exceeds the storage safety ceiling";
  capacity Tickets ~used:(previous_used hot_ticket_count) ~attempted:(hot_ticket_count t);
  capacity
    Projects
    ~used:(previous_used (fun state -> Map.length state.projects))
    ~attempted:(Map.length t.projects);
  capacity
    Milestones
    ~used:(previous_used (fun state -> Map.length state.milestones))
    ~attempted:(Map.length t.milestones);
  Map.iter t.projects ~f:(fun p ->
    valid_title p.Project.title;
    bounded p.description 65_536;
    require
      (p.priority >= 0 && p.priority <= 4)
      Invalid_argument
      "invalid project priority";
    bounded p.summary 65_536;
    bounded p.acceptance_criteria 65_536;
    require (p.revision > 0) Corrupt_store "invalid project revision";
    Option.iter p.handoff ~f:(fun handoff ->
      ignore (Project_completion.Handoff.jsonaf_of_t handoff : Jsonaf.t);
      require
        (Project_completion.Handoff.project_revision handoff <= p.revision)
        Corrupt_store
        "project handoff is ahead of project revision";
      List.iter (Project_completion.Handoff.resource_ids handoff) ~f:(fun id ->
        require (Map.mem t.resources id) Not_found "project handoff resource missing"));
    if Domain_command.Status.equal p.status Done
    then (
      let counts = Project_completion.counts (project_completion t p) in
      require
        (counts.unfinished_tickets = 0
         && counts.unfinished_milestones = 0
         && counts.claimed_tickets = 0
         && counts.active_attempts = 0)
        Blocked
        "reopen the project before introducing unfinished or owned work"));
  Map.iter t.milestones ~f:(fun milestone ->
    valid_title milestone.Milestone.title;
    bounded milestone.description 65_536;
    require (milestone.revision > 0) Corrupt_store "invalid milestone revision";
    ignore (find_project t milestone.project : Project.t);
    Option.iter milestone.target_date ~f:(fun date ->
      require
        (Result.is_ok
           (Or_error.try_with (fun () ->
              let parsed = Date.of_string date in
              if not (String.equal (Date.to_string parsed) date)
              then failwith "noncanonical date")))
        Invalid_argument
        "invalid milestone date"));
  let valid_reason reason =
    bounded reason 65_536;
    require
      (not (String.is_empty (String.strip reason)))
      Invalid_argument
      "reason cannot be empty"
  in
  let validate_ticket ticket =
    Option.iter ticket.Ticket.hold ~f:(fun hold ->
      valid_reason hold.Hold.reason;
      bounded hold.timestamp 128);
    require
      (List.length ticket.waivers
       = Set.length
           (Id.Ticket.Set.of_list
              (List.map ticket.waivers ~f:(fun waiver -> waiver.Waiver.prerequisite))))
      Corrupt_store
      "duplicate waiver";
    List.iter ticket.waivers ~f:(fun waiver ->
      valid_reason waiver.Waiver.reason;
      bounded waiver.timestamp 128;
      require
        (List.mem ticket.prerequisites waiver.prerequisite ~equal:Id.Ticket.equal)
        Corrupt_store
        "waiver without dependency");
    require
      (List.length ticket.related <= 100
       && List.length ticket.related = Set.length (Id.Ticket.Set.of_list ticket.related))
      Invalid_argument
      "related links require distinct IDs and at most100 endpoints";
    List.iter ticket.related ~f:(fun id ->
      require
        (not (Id.Ticket.equal id ticket.id))
        Conflict
        "ticket cannot relate to itself";
      let other = find_ticket t id in
      require
        (List.mem other.related ticket.id ~equal:Id.Ticket.equal)
        Corrupt_store
        "related link is not symmetric");
    require
      (Option.exists
         (Map.find t.ticket_keys ticket.display_key)
         ~f:(Id.Ticket.equal ticket.id))
      Corrupt_store
      "ticket display index differs";
    valid_title ticket.Ticket.title;
    bounded ticket.description 65_536;
    bounded ticket.created_at 128;
    require
      (ticket.next_token > 0
       && ticket.next_token <= ticket.revision + 1
       && ticket.membership_revision > 0
       && ticket.membership_revision <= ticket.revision)
      Corrupt_store
      "claim token counter exceeds committed ticket history";
    require
      (ticket.created_sequence > 0 && ticket.created_sequence <= t.revision + 1)
      Corrupt_store
      "invalid ticket creation sequence";
    bounded ticket.updated_at 128;
    bounded ticket.acceptance_criteria 65_536;
    require
      (ticket.priority >= 0 && ticket.priority <= 4)
      Invalid_argument
      "priority must be 0 (none) through 4 (low)";
    require
      (List.length ticket.labels <= 100
       && List.length ticket.labels = Set.length (Id.Label.Set.of_list ticket.labels))
      Invalid_argument
      "duplicate labels or more than 100 labels";
    List.iter ticket.labels ~f:(fun id ->
      ignore (Workflow.label t.workflow id : Workflow.Label.t));
    Option.iter ticket.assignee ~f:(fun id ->
      ignore (Workflow.actor t.workflow id : Workflow.Actor.t));
    Option.iter ticket.status_id ~f:(fun id ->
      require
        (Domain_command.Status.equal
           (Workflow.status t.workflow id).category
           ticket.status)
        Conflict
        "status category differs from catalog");
    require
      (ticket.created_order > 0 && ticket.created_order <= Map.length t.tickets)
      Corrupt_store
      "invalid ticket creation order";
    Option.iter ticket.reopened_token ~f:(fun token ->
      require
        (token > 0 && token <= ticket.next_token)
        Corrupt_store
        "invalid reopening token");
    List.iter ticket.reassessments ~f:(fun r ->
      bounded r.Reassessment.reason 65536;
      bounded r.timestamp 128;
      require
        (r.reopened_revision > 0
         && r.reopened_revision <= t.revision + 1
         && not (String.is_empty (String.strip r.reason)))
        Corrupt_store
        "invalid reassessment";
      ignore (find_ticket t r.prerequisite : Ticket.t));
    require
      (ticket.revision > 0 && ticket.next_token > 0)
      Corrupt_store
      "invalid ticket counters";
    Option.iter ticket.project ~f:(fun id ->
      require (Map.mem t.projects id) Not_found "project not found");
    Option.iter ticket.milestone ~f:(fun id ->
      let milestone = find_milestone t id in
      require
        (Option.value_map
           ticket.project
           ~default:false
           ~f:(Id.Project.equal milestone.project))
        Conflict
        "milestone belongs to another project");
    require
      (Option.is_none ticket.claim || active_scope t ticket)
      Conflict
      "cannot archive claimed work";
    if active_scope t ticket
    then
      List.iter ticket.prerequisites ~f:(fun id ->
        let prerequisite = find_ticket t id in
        require
          (waived ticket id
           || active_scope t prerequisite
           || Domain_command.Status.equal prerequisite.status Done)
          Conflict
          "archive would hide an unfinished prerequisite");
    Option.iter ticket.parent ~f:(fun id ->
      let parent = find_ticket t id in
      require
        (Option.equal Id.Project.equal parent.project ticket.project)
        Conflict
        "parent project differs";
      check_acyclic t ~from:id ~target:ticket.id ~parents:true);
    require
      (List.length ticket.prerequisites
       = Set.length (Id.Ticket.Set.of_list ticket.prerequisites))
      Corrupt_store
      "duplicate prerequisite";
    List.iter ticket.prerequisites ~f:(fun id ->
      ignore (find_ticket t id : Ticket.t);
      check_acyclic t ~from:id ~target:ticket.id ~parents:false);
    Option.iter ticket.claim ~f:(fun claim ->
      require
        (Domain_command.Status.equal ticket.status In_progress)
        Corrupt_store
        "claimed ticket is not in progress";
      require
        (claim.Claim.token < ticket.next_token && claim.token > 0)
        Corrupt_store
        "invalid claim token";
      require
        (Int.equal claim.token (Allocation_lease.epoch claim.lease))
        Corrupt_store
        "claim lease epoch differs from fencing token")
  in
  (match ticket_changes with
   | Some tickets -> List.iter tickets ~f:validate_ticket
   | None ->
     Map.iter t.tickets ~f:validate_ticket;
     (* Preserve the direct-edge cycle paths above before checking the additional
        edges introduced by inheritance. Both checks validate the final state. *)
     Hierarchy_graph.validate (hierarchy_graph t) ~tickets:(Map.keys t.tickets)
     |> unwrap_domain);
  Map.iter t.handoffs ~f:(fun handoff ->
    require
      (List.length handoff.Handoff.resources <= 100)
      Invalid_argument
      "too many handoff resources";
    List.iter handoff.resources ~f:(fun id -> validate_target t (Resource id)));
  capacity
    Resources
    ~used:(previous_used (fun state -> Map.length state.resources))
    ~attempted:(Map.length t.resources);
  Map.iter t.resources ~f:(fun resource ->
    Resource.validate resource;
    List.iter resource.metadata.targets ~f:(validate_target t));
  capacity
    Referenced_resource_bytes
    ~used:(previous_used (fun state -> resource_admission_bytes state.resources))
    ~attempted:(resource_admission_bytes t.resources)
;;

let validate ?previous t = validate_projection ?previous ~ticket_changes:None t

let validate_successor ?replay ~previous t =
  validate_projection
    ?replay
    ~previous
    ~ticket_changes:(ticket_changes_for_validation ~previous t)
    t
;;

let validate_new_claim_run t (claim : Claim.t) =
  Option.iter claim.run_id ~f:(fun id ->
    Option.iter (Agent_run.get_run t.agent_runs id) ~f:(fun registered ->
      require
        (Id.Actor.equal registered.actor claim.actor)
        Conflict
        "registered claimant run belongs to another actor";
      require
        (not (Agent_run.Status.terminal registered.status))
        Conflict
        "cannot grant a claim to a terminal run"))
;;

let validate_terminal_reconciliation_owner t (attempt : Attempt.t) ~actor ~run =
  let registered =
    match Agent_run.get_run t.agent_runs attempt.run with
    | Some registered -> registered
    | None -> Json.fail Not_found "reconciliation consumer run not found"
  in
  require
    (Id.Actor.equal registered.actor actor
     && Option.exists run ~f:(Id.Run.equal attempt.run))
    Stale_claim
    "terminal reconciliation actor or run differs from its recorded consumer"
;;

let to_json t =
  Json.obj
    [ "workspace_id", Id.Workspace.jsonaf_of_t t.workspace
    ; "name", Json.string (name t)
    ; "revision", Json.int t.revision
    ; "settings", Workspace_settings.jsonaf_of_t t.settings
    ; "workflow", Workflow.to_json t.workflow
    ; "projects", `Array (List.map (Map.data t.projects) ~f:Project.jsonaf_of_t)
    ; "milestones", `Array (List.map (Map.data t.milestones) ~f:Milestone.jsonaf_of_t)
    ; "tickets", `Array (List.map (Map.data t.tickets) ~f:Ticket.jsonaf_of_t)
    ; ( "ticket_recoveries"
      , `Array (List.map (Map.data t.ticket_recoveries) ~f:Ticket_recovery.jsonaf_of_t) )
    ; "facts", Facts.to_json t.facts
    ; "communication", Communication.to_json t.communication
    ; "agent_runs", Agent_run.to_json t.agent_runs
    ; ( "hierarchy_policies"
      , `Array
          (List.map
             (Map.data t.hierarchy_policies)
             ~f:Hierarchy_policy.Definition.jsonaf_of_t) )
    ; "amendments", Ticket_amendment.to_json t.amendments
    ; "evidence", Evidence.to_json t.evidence
    ; "policies", Agent_run_policy.to_json t.policies
    ; "comments", Discussion.to_json t.discussion
    ; "handoffs", `Array (List.map (Map.data t.handoffs) ~f:Handoff.jsonaf_of_t)
    ; "resources", `Array (List.map (Map.data t.resources) ~f:Resource.jsonaf_of_t)
    ; "activity", `Array (List.rev t.activity)
    ]
;;

let blob_digests t =
  Map.data t.resources
  |> List.concat_map ~f:(fun r ->
    List.map r.Resource.versions ~f:(fun v -> v.Resource.Version.digest))
  |> List.dedup_and_sort ~compare:String.compare
;;

let blob_references t =
  Map.data t.resources
  |> List.concat_map ~f:(fun r ->
    List.map r.Resource.versions ~f:(fun v -> v.Resource.Version.digest, v.size_bytes))
;;

let resource_version t id ~revision =
  Json.decode (fun () ->
    let resource =
      match Map.find t.resources id with
      | Some r -> r
      | None -> Json.fail Not_found "resource not found"
    in
    Resource.get_version resource ~revision)
;;

let validate_run_actor t ~run ~actor =
  Json.decode (fun () ->
    let registered =
      match Agent_run.get_run t.agent_runs run with
      | Some r -> r
      | None -> Json.fail Not_found "run not registered"
    in
    require
      (Id.Actor.equal registered.actor actor)
      Conflict
      "run actor attribution differs")
;;

let agent_runs t = t.agent_runs
let amendments t = t.amendments
let evidence t = t.evidence
let communication t = t.communication
let policies t = t.policies

let coordination_tickets ?run ?now_unix_ms t =
  Map.data t.tickets
  |> List.filter ~f:(fun ticket -> not ticket.Ticket.archived)
  |> List.map ~f:(fun ticket ->
    { Coordinator.Ticket.id = ticket.id
    ; project = ticket.project
    ; title = ticket.title
    ; status = ticket.status
    ; prerequisites = ticket.prerequisites
    ; ready =
        List.for_all (eligibility_reasons ?run ?now_unix_ms t ticket) ~f:(function
          | Eligibility_reason.Coordination _ | Coordination_clock_required _ -> true
          | Archived_scope
          | Status _
          | Held _
          | Claimed _
          | Prerequisite _
          | Inherited_prerequisite _ -> false)
    ; blockers = readiness_view ?run ?now_unix_ms t ticket
    ; claim =
        Option.map ticket.claim ~f:(fun c ->
          { Coordinator.Claim.actor = c.actor
          ; run = c.run_id
          ; token = c.token
          ; lease = c.lease
          })
    })
;;

let admission t =
  let meter limit used =
    unwrap_domain (Admission.create ~profile:t.capacity limit ~used)
  in
  [ meter Planning_payload_bytes t.retained_bytes
  ; meter Tickets (hot_ticket_count t)
  ; meter Projects (Map.length t.projects)
  ; meter Milestones (Map.length t.milestones)
  ; meter Resources (Map.length t.resources)
  ; meter Referenced_resource_bytes (resource_admission_bytes t.resources)
  ]
  @ Facts.admission ~profile:t.capacity t.facts
;;

let project_view (value : Project.t) : Planning_wire.Project.t =
  { project_id = value.id
  ; title = value.title
  ; description = value.description
  ; revision = value.revision
  ; status = value.status
  ; priority = value.priority
  ; summary = value.summary
  ; acceptance_criteria = value.acceptance_criteria
  ; archived = value.archived
  ; handoff = value.handoff
  }
;;

let milestone_view (value : Milestone.t) : Planning_wire.Milestone.t =
  { milestone_id = value.id
  ; project_id = value.project
  ; title = value.title
  ; description = value.description
  ; target_date = value.target_date
  ; status = value.status
  ; revision = value.revision
  ; archived = value.archived
  }
;;

let workspace_settings_view (value : Workspace_settings.t)
  : Planning_wire.Workspace_settings.t
  =
  { description = value.description
  ; instructions = value.instructions
  ; summary = value.summary
  ; revision = value.revision
  ; name = value.name
  ; archived = value.archived
  }
;;

let project_view_json value = Planning_wire.Response.data (Project (project_view value))

let milestone_view_json value =
  match Api_codec.encode Planning_wire.Milestone.codec (milestone_view value) with
  | Ok json -> json
  | Error problem -> raise (Api_method.Invalid_response ("milestone projection", problem))
;;
