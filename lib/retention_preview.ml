open Core

type status =
  | Disabled
  | Missing_destination
  | Destination_unavailable
  | Below_watermark
  | Insufficient_space
  | No_eligible
  | Ready
[@@deriving equal]

let status_name = function
  | Disabled -> "disabled"
  | Missing_destination -> "missing_destination"
  | Destination_unavailable -> "destination_unavailable"
  | Below_watermark -> "below_watermark"
  | Insufficient_space -> "insufficient_space"
  | No_eligible -> "no_eligible"
  | Ready -> "ready"
;;

module Observation = struct
  type 'id t =
    { id : 'id
    ; updated_unix_ms : int64 option
    ; exclusions : string list
    }

  let eligible t = List.is_empty t.exclusions

  let compare left right ~compare_id =
    let age =
      match left.updated_unix_ms, right.updated_unix_ms with
      | Some left, Some right -> Int64.compare left right
      | None, None -> 0
      | Some _, None -> -1
      | None, Some _ -> 1
    in
    if age = 0 then compare_id left.id right.id else age
  ;;

  let to_json observations ~id_json =
    let exclusions, eligible =
      List.fold observations ~init:(String.Map.empty, 0) ~f:(fun (counts, eligible) t ->
        if List.is_empty t.exclusions
        then counts, eligible + 1
        else
          ( List.fold t.exclusions ~init:counts ~f:(fun counts reason ->
              Map.update counts reason ~f:(function
                | Some count -> count + 1
                | None -> 1))
          , eligible ))
    in
    let items = List.take observations 100 in
    Json.obj
      [ "eligible", Json.int eligible
      ; "excluded", Json.int (List.length observations - eligible)
      ; ( "exclusions"
        , Json.obj
            (Map.to_alist exclusions
             |> List.map ~f:(fun (reason, n) -> reason, Json.int n)) )
      ; "omitted_items", Json.int (List.length observations - List.length items)
      ; ( "items"
        , `Array
            (List.map items ~f:(fun t ->
               Json.obj
                 [ "id", id_json t.id
                 ; ( "updated_unix_ms"
                   , Option.value_map t.updated_unix_ms ~default:`Null ~f:Json.int64 )
                 ; "exclusions", `Array (List.map t.exclusions ~f:Json.string)
                 ])) )
      ]
  ;;
end

type t =
  { status : status
  ; pressure : Retention_policy.pressure
  ; cutoff_unix_ms : int64
  ; session_observations : Session_id.t Observation.t list
  ; ticket_observations : Id.Ticket.t Observation.t list
  ; sessions : Session_id.Set.t
  ; tickets : Ticket_retention.Candidate.t list
  ; history_estimate : Session_store.Cold.estimate
  ; ticket_archive_bytes : int
  ; source_space : Platform.Filesystem_space.t option
  ; destination_space : Platform.Filesystem_space.t option
  ; same_device : bool option
  ; reserve_bytes : int64
  }

let status t = t.status
let sessions t = t.sessions
let tickets t = t.tickets
let history_estimate t = t.history_estimate
let ticket_archive_bytes t = t.ticket_archive_bytes

let eligible_sessions t =
  List.filter_map t.session_observations ~f:(fun observation ->
    Option.some_if (Observation.eligible observation) observation.id)
  |> Session_id.Set.of_list
;;

let eligible_tickets t =
  List.filter_map t.ticket_observations ~f:(fun observation ->
    Option.some_if (Observation.eligible observation) observation.id)
  |> Id.Ticket.Set.of_list
;;

let reserve_available t =
  let available space =
    Option.exists space ~f:(fun space ->
      Int64.(space.Platform.Filesystem_space.available_bytes >= t.reserve_bytes))
  in
  available t.source_space && available t.destination_space
;;

let attempt_sessions runs (attempt : Attempt.t) =
  attempt.sessions
  @ Option.value_map (Agent_run.get_run runs attempt.run) ~default:[] ~f:(fun run ->
    run.sessions)
;;

let session_age history session =
  match Session.created_at_unix_ms session, Session.last_event_at_unix_ms session with
  | Some created, Some updated when Int64.(updated < created) -> None
  | _, Some updated -> Some updated
  | created, None ->
    if Session_store.Capture.upper_bound history ~session:(Session.id session) = 0
    then created
    else None
;;

let session_observations (policy : Retention_policy.t) state history ~cutoff_unix_ms =
  let runs = State.agent_runs state in
  let active_runs, active_run_sessions =
    List.fold
      (Agent_run.runs runs)
      ~init:(Id.Run.Set.empty, Session_id.Set.empty)
      ~f:(fun (active_runs, active_sessions) run ->
        if Agent_run.Status.terminal run.status
        then active_runs, active_sessions
        else
          ( Set.add active_runs run.id
          , Set.union active_sessions (Session_id.Set.of_list run.sessions) ))
  in
  let active_attempt_sessions, active_run_sessions, pinned_ticket_sessions =
    List.fold
      (Agent_run.attempts runs)
      ~init:(Session_id.Set.empty, active_run_sessions, Session_id.Set.empty)
      ~f:(fun (active_attempts, active_runs_sessions, pinned) attempt ->
        let sessions = attempt_sessions runs attempt |> Session_id.Set.of_list in
        let active_attempts =
          if Attempt.State.terminal attempt.state
          then active_attempts
          else Set.union active_attempts sessions
        in
        let active_runs_sessions =
          if Set.mem active_runs attempt.run
          then Set.union active_runs_sessions sessions
          else active_runs_sessions
        in
        let pinned =
          if Set.mem policy.pinned_tickets attempt.ticket
          then Set.union pinned sessions
          else pinned
        in
        active_attempts, active_runs_sessions, pinned)
  in
  let pinned_events =
    State.history_event_references state
    |> List.map ~f:(fun reference -> reference.Session.Event_ref.session)
    |> Session_id.Set.of_list
  in
  let cold = Session_store.Capture.cold_sessions history in
  let candidates =
    Session_store.Capture.sessions history
    |> List.map ~f:(fun session ->
      let id = Session.id session in
      let updated_unix_ms = session_age history session in
      let run = Session.run session in
      let active_scope, pinned_scope =
        List.fold
          (Session.scopes session)
          ~init:(false, false)
          ~f:(fun (active, pinned) -> function
          | Entity_ref.Ticket ticket ->
            ( active || not (State.ticket_is_terminal state ticket)
            , pinned || Set.mem policy.pinned_tickets ticket )
          | Workspace | Project _ | Milestone _ | Resource _ -> active, pinned)
      in
      let exclusions =
        [ Set.mem cold id, "already_cold"
        ; not (Session.archived session), "session_open"
        ; Set.mem policy.pinned_sessions id, "pinned_session"
        ; Set.mem pinned_events id, "pinned_event"
        ; pinned_scope || Set.mem pinned_ticket_sessions id, "pinned_ticket"
        ; active_scope, "active_ticket"
        ; ( Set.mem active_run_sessions id || Option.exists run ~f:(Set.mem active_runs)
          , "active_run" )
        ; ( Option.exists run ~f:(fun run -> Option.is_none (Agent_run.get_run runs run))
          , "unknown_run" )
        ; Set.mem active_attempt_sessions id, "active_attempt"
        ; Option.is_none updated_unix_ms, "unknown_activity"
        ; ( Option.exists updated_unix_ms ~f:(fun updated ->
              Int64.(updated > cutoff_unix_ms))
          , "recent_activity" )
        ]
        |> List.filter_map ~f:(fun (excluded, reason) -> Option.some_if excluded reason)
      in
      { Observation.id; updated_unix_ms; exclusions }, Session.parent session)
  in
  let parents =
    List.filter_map candidates ~f:(fun (observation, parent) ->
      Option.map parent ~f:(fun parent ->
        observation.id, parent.Session.Event_ref.session))
    |> Session_id.Map.of_alist_exn
  in
  let rec protect_ancestors id protected =
    match Map.find parents id with
    | None -> protected
    | Some parent when Set.mem protected parent -> protected
    | Some parent -> protect_ancestors parent (Set.add protected parent)
  in
  let protected =
    List.fold candidates ~init:Session_id.Set.empty ~f:(fun protected (observation, _) ->
      if Observation.eligible observation || Set.mem cold observation.id
      then protected
      else protect_ancestors observation.id protected)
  in
  List.map candidates ~f:(fun (observation, _) ->
    if Set.mem protected observation.id
    then { observation with exclusions = "retained_child" :: observation.exclusions }
    else observation)
  |> List.sort ~compare:(Observation.compare ~compare_id:Session_id.compare)
;;

let ticket_observations (policy : Retention_policy.t) state history candidates =
  let pinned_scopes =
    Set.fold policy.pinned_sessions ~init:Id.Ticket.Set.empty ~f:(fun pinned session ->
      Option.value_map
        (Session_store.Capture.session history session)
        ~default:pinned
        ~f:(fun session ->
          List.fold (Session.scopes session) ~init:pinned ~f:(fun pinned -> function
            | Entity_ref.Ticket id -> Set.add pinned id
            | Workspace | Project _ | Milestone _ | Resource _ -> pinned)))
  in
  let runs = State.agent_runs state in
  List.map candidates ~f:(fun (candidate : Ticket_retention.Candidate.t) ->
    let exclusions = List.map candidate.exclusions ~f:Ticket_retention.Exclusion.name in
    let exclusions =
      if Set.mem policy.pinned_tickets candidate.ticket
      then "pinned_ticket" :: exclusions
      else exclusions
    in
    let ticket_uses_pinned_session =
      Set.mem pinned_scopes candidate.ticket
      || List.exists
           (Agent_run.attempts_for_ticket runs candidate.ticket)
           ~f:(fun attempt ->
             List.exists
               (attempt_sessions runs attempt)
               ~f:(Set.mem policy.pinned_sessions))
    in
    let exclusions =
      if ticket_uses_pinned_session then "pinned_session" :: exclusions else exclusions
    in
    ( { Observation.id = candidate.ticket
      ; updated_unix_ms = candidate.updated_unix_ms
      ; exclusions
      }
    , candidate ))
;;

let empty_history =
  { Session_store.Cold.commits = 0
  ; metadata_bytes = 0
  ; reclaimable_bytes = 0
  ; copy_bytes = 0
  }
;;

let history_cohort history available ~max_items ~max_bytes =
  let available = List.take available max_items |> Array.of_list in
  let estimate count =
    if count = 0
    then Session_id.Set.empty, empty_history
    else (
      let sessions =
        Array.sub available ~pos:0 ~len:count |> Array.to_list |> Session_id.Set.of_list
      in
      sessions, Session_store.Cold.estimate history ~sessions)
  in
  let rec fit lower upper best =
    if lower > upper
    then best
    else (
      let middle = lower + ((upper - lower) / 2) in
      let ((_, metadata) as cohort) = estimate middle in
      if metadata.copy_bytes <= max_bytes
      then fit (middle + 1) upper cohort
      else fit lower (middle - 1) best)
  in
  let maximum = Array.length available in
  let ((_, metadata) as complete) = estimate maximum in
  if metadata.copy_bytes <= max_bytes
  then complete
  else fit 1 (maximum - 1) (Session_id.Set.empty, empty_history)
;;

let ticket_cohort state candidates ~max_items ~max_bytes =
  let max_bytes = Int.min max_bytes Ticket_retention.max_cohort_bytes in
  let rec select candidates selected selection_count bytes =
    if selection_count >= max_items || bytes >= max_bytes
    then List.rev selected, bytes
    else (
      match candidates with
      | [] -> List.rev selected, bytes
      | (candidate : Ticket_retention.Candidate.t) :: remaining ->
        let size = State.ticket_archive_size state candidate.ticket in
        if size <= Ticket_retention.max_archive_bytes && bytes + size <= max_bytes
        then select remaining (candidate :: selected) (selection_count + 1) (bytes + size)
        else select remaining selected selection_count bytes)
  in
  select candidates [] 0 0
;;

let create
      ?(cohort : Retention_control.cohort option)
      (policy : Retention_policy.t)
      ~forced
      ~(pressure : Retention_policy.pressure)
      ~now_unix_ms
      ~state
      ~history
      ~tickets
      ~source_space
      ~destination_space
  =
  if
    not
      (Id.Workspace.equal
         (State.workspace state)
         (Session_store.Capture.workspace history))
  then invalid_arg "retention preview captures belong to different workspaces";
  let cutoff_unix_ms = Retention_policy.cutoff_unix_ms policy ~now_unix_ms in
  let session_observations = session_observations policy state history ~cutoff_unix_ms in
  let observed_tickets = ticket_observations policy state history tickets in
  let sessions =
    if forced || pressure.history
    then
      List.filter_map session_observations ~f:(fun observation ->
        Option.some_if
          (Observation.eligible observation
           && Option.for_all cohort ~f:(fun c -> Set.mem c.sessions observation.id))
          observation.id)
    else []
  in
  let ticket_candidates =
    if forced || pressure.tickets
    then
      List.filter_map observed_tickets ~f:(fun (observation, candidate) ->
        Option.some_if
          (Observation.eligible observation
           && Option.for_all cohort ~f:(fun c ->
             Option.equal
               Int.equal
               (Map.find c.tickets candidate.ticket)
               (Some candidate.revision)))
          candidate)
    else []
  in
  let select ~max_bytes =
    let sessions, history_estimate =
      history_cohort history sessions ~max_items:policy.max_items ~max_bytes
    in
    let tickets, ticket_bytes =
      ticket_cohort
        state
        ticket_candidates
        ~max_items:(policy.max_items - Set.length sessions)
        ~max_bytes:(max_bytes - history_estimate.copy_bytes)
    in
    sessions, history_estimate, tickets, ticket_bytes
  in
  let same_device =
    Option.map2 source_space destination_space ~f:(fun source destination ->
      Int64.equal
        source.Platform.Filesystem_space.device
        destination.Platform.Filesystem_space.device)
  in
  let empty = Session_id.Set.empty, empty_history, [], 0 in
  let has_selection (sessions, _, tickets, _) =
    not (Set.is_empty sessions && List.is_empty tickets)
  in
  let status, (sessions, history_estimate, tickets, ticket_archive_bytes) =
    if not policy.enabled
    then Disabled, empty
    else if Option.is_none policy.destination
    then Missing_destination, empty
    else if Option.is_none destination_space
    then Destination_unavailable, empty
    else if not (forced || pressure.history || pressure.tickets)
    then Below_watermark, empty
    else if List.is_empty sessions && List.is_empty ticket_candidates
    then No_eligible, empty
    else (
      match source_space, destination_space with
      | Some source, Some destination ->
        let available =
          Int64.(
            min source.available_bytes destination.available_bytes - policy.reserve_bytes)
        in
        if Int64.(available <= 0L)
        then Insufficient_space, empty
        else (
          let max_bytes =
            Int64.min available (Int64.of_int policy.max_bytes) |> Int64.to_int_exn
          in
          let selected = select ~max_bytes in
          if has_selection selected
          then Ready, selected
          else if
            max_bytes < policy.max_bytes
            && has_selection (select ~max_bytes:policy.max_bytes)
          then Insufficient_space, empty
          else No_eligible, empty)
      | None, _ | _, None -> Destination_unavailable, empty)
  in
  { status
  ; pressure
  ; cutoff_unix_ms
  ; session_observations
  ; ticket_observations = List.map observed_tickets ~f:fst
  ; sessions
  ; tickets
  ; history_estimate
  ; ticket_archive_bytes
  ; source_space
  ; destination_space
  ; same_device
  ; reserve_bytes = policy.reserve_bytes
  }
;;

let to_json t =
  let flag value = if value then `True else `False in
  let available_bytes space =
    Option.value_map space ~default:`Null ~f:(fun space ->
      Json.int64 space.Platform.Filesystem_space.available_bytes)
  in
  let cold = t.history_estimate in
  Json.obj
    [ "status", Json.string (status_name t.status)
    ; "cutoff_unix_ms", Json.int64 t.cutoff_unix_ms
    ; "history_pressure", flag t.pressure.history
    ; "ticket_pressure", flag t.pressure.tickets
    ; "source_available_bytes", available_bytes t.source_space
    ; "destination_available_bytes", available_bytes t.destination_space
    ; "reserve_bytes", Json.int64 t.reserve_bytes
    ; "same_device", Option.value_map t.same_device ~default:`Null ~f:flag
    ; ( "history_candidates"
      , Observation.to_json t.session_observations ~id_json:Session_id.jsonaf_of_t )
    ; ( "ticket_candidates"
      , Observation.to_json t.ticket_observations ~id_json:Id.Ticket.jsonaf_of_t )
    ; ( "selected_sessions"
      , `Array (Set.to_list t.sessions |> List.map ~f:Session_id.jsonaf_of_t) )
    ; ( "selected_tickets"
      , `Array
          (List.map t.tickets ~f:(fun candidate -> Id.Ticket.jsonaf_of_t candidate.ticket))
      )
    ; "estimated_history_commits", Json.int cold.commits
    ; "estimated_history_metadata_bytes", Json.int cold.metadata_bytes
    ; "estimated_source_reclaimable_bytes", Json.int cold.reclaimable_bytes
    ; ( "estimated_device_reclaimable_bytes"
      , Option.value_map t.same_device ~default:`Null ~f:(fun same_device ->
          Json.int (if same_device then 0 else cold.reclaimable_bytes)) )
    ; "estimated_copy_bytes", Json.int (cold.copy_bytes + t.ticket_archive_bytes)
    ; "ticket_archive_bytes", Json.int t.ticket_archive_bytes
    ]
;;
