open Core

let layout method_ =
  if
    List.mem
      ([ "ticket.hierarchy.get"; "ticket.read"; "run.sessions" ]
       @ Ticket_amendment_api.query_methods
       @ Brief_api.query_methods
       @ Facts.query_methods
       @ Ticket_recovery.query_methods)
      method_
      ~equal:String.equal
  then Api_response.Layout.Planning_read
  else if List.mem Communication.query_methods method_ ~equal:String.equal
  then Api_response.Layout.Domain_query Communication
  else if List.mem Evidence.query_methods method_ ~equal:String.equal
  then Domain_query Evidence
  else if List.mem Agent_run.query_methods method_ ~equal:String.equal
  then (
    match method_ with
    | "run.get"
    | "attempt.get"
    | "reservation.get"
    | "reservation.path.get"
    | "ticket.paths.get"
    | "condition.get"
    | "recovery.get" -> Domain_record Runs
    | _ -> Domain_query Runs)
  else if List.mem Agent_run_policy.query_methods method_ ~equal:String.equal
  then Domain_query Policy
  else if
    List.mem
      (History_command.query_methods @ History_command.mutation_methods)
      method_
      ~equal:String.equal
  then History
  else (
    match method_ with
    | "coordinator.overview" -> Workspace_view
    | "workspace.retention_configure"
    | "workspace.retention_run"
    | "workspace.create"
    | "workspace.register"
    | "workspace.open"
    | "workspace.close"
    | "workspace.unregister"
    | "workspace.export"
    | "daemon.export_all"
    | "workspace.restore"
    | "daemon.restore_all"
    | "restore.cancel"
    | "export.cancel"
    | "export.retry" -> Registry_write
    | "export.list" -> Snapshot_read
    | "changes.read" | "changes.wait" -> Feed
    | "attention.read"
    | "attention.wait"
    | "actor.overview"
    | "workspace.get"
    | "usage.aggregate"
    | "workspace.metrics"
    | "transaction.preflight"
    | "ticket.resume"
    | "activity.digest"
    | "workspace.overview"
    | "reservation.contention"
    | "participant.list"
    | "actor.list"
    | "label.list"
    | "status.list"
    | "project.list"
    | "project.get"
    | "project.readiness"
    | "project.brief"
    | "milestone.list"
    | "milestone.get"
    | "ticket.list"
    | "ticket.ready"
    | "ticket.resolve"
    | "ticket.context"
    | "ticket.blockers"
    | "ticket.readiness"
    | "comment.list"
    | "comment.get"
    | "comment.history"
    | "handoff.get"
    | "handoff.history"
    | "activity.read"
    | "activity.since"
    | "search.query"
    | "resource.list"
    | "resource.get"
    | "resource.history" -> Planning_read
    | "workspace.retention_preview"
    | "workspace.retention_status"
    | "workspace.ticket_archive"
    | "initialize"
    | "daemon.shutdown"
    | "daemon.load"
    | "daemon.health"
    | "workspace.list"
    | "export.verify"
    | "export.get"
    | "workspace.receipt"
    | "registry.receipt"
    | "upload.begin"
    | "upload.chunk"
    | "upload.abort"
    | "upload.status"
    | "upload.list"
    | "resource.read"
    | "resource.read_chunk"
    | "resource.read_text"
    | "run.heartbeat"
    | "run.heartbeat_get" -> Value
    | _ -> Planning_write)
;;
