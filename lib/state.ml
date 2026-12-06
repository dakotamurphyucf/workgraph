type t = Planning_state.t
type prepared = Planning_prepare.t

module Observation = Planning_prepare.Observation
module Submission = Planning_prepare.Submission

let empty = Planning_state.empty
let empty_with_capacity = Planning_state.empty_with_capacity
let revision = Planning_state.revision
let capacity (t : t) = t.capacity
let workspace = Planning_state.workspace
let name = Planning_state.name
let archived = Planning_state.archived
let hot_ticket_count = Planning_state.hot_ticket_count
let ticket_retention_candidates = Planning_state.ticket_retention_candidates
let ticket_archive t ticket = Core.Map.find t.Planning_state.ticket_archives ticket
let has_ticket_archive t = not (Core.Map.is_empty t.Planning_state.ticket_archives)

let ticket_archive_size t ticket =
  String.length (Planning_state.ticket_archive_bytes t ticket)
;;

let ticket_is_terminal = Planning_state.ticket_is_terminal
let history_event_references = Planning_state.history_event_references
let prepare_ticket_retention = Planning_prepare.prepare_ticket_retention
let is_ticket_retention = Planning_prepare.is_ticket_retention
let agent_runs = Planning_state.agent_runs
let amendments = Planning_state.amendments
let evidence = Planning_state.evidence
let communication = Planning_state.communication
let policies = Planning_state.policies
let admission = Planning_state.admission
let metrics = Planning_metrics.capture
let coordination_tickets = Planning_state.coordination_tickets
let to_json = Planning_state.to_json
let blob_digests = Planning_state.blob_digests
let blob_references = Planning_state.blob_references
let resource_version = Planning_state.resource_version
let validate_targets = Planning_state.validate_targets
let validate_history = Planning_state.validate_history
let validate_run_actor = Planning_state.validate_run_actor
let prepare = Planning_prepare.prepare
let prepare_submission = Planning_prepare.prepare_submission
let candidate = Planning_prepare.candidate
let expanded_operation_count = Planning_prepare.expanded_operation_count
let events = Planning_prepare.events
let result = Planning_prepare.result
let blobs = Planning_prepare.blobs
let required_blobs = Planning_prepare.required_blobs

let replay ?defer_search_index t payload =
  Planning_replay.replay ?defer_search_index t payload
;;

let replay_validated = Planning_replay.replay_validated
let index_search_since ~previous t = Planning_state.index_search_since t ~previous

let search_index_base (t : t) =
  Planning_state.empty_with_capacity
    ~capacity:t.capacity
    ~workspace:t.workspace
    ~name:t.name
  |> Planning_state.unwrap_domain
;;

let query = Planning_query.query
let query_with_texts = Planning_query.query_with_texts
let query_with_text_capture = Planning_query.query_with_text_capture
let search_resources = Planning_search.search_resources
let readable_files = Planning_render.readable_files
