open Core

let methods =
  let open Api_codec in
  let empty = object_ Fields.empty in
  let module F = Fields in
  let ( ++ ) = F.both in
  let count = decimal ~max:Int.max_value in
  let bytes = decimal64 ~max:Int64.max_value in
  let ticket_id = Coordination_wire.id Id.Ticket.of_string Id.Ticket.to_string in
  let session_id = Coordination_wire.id Session_id.of_string Session_id.to_string in
  let observations identity =
    let item =
      object_
        (F.required "id" identity
         ++ F.required "updated_unix_ms" (nullable bytes)
         ++ F.required "exclusions" (list (text ~max_bytes:96) ~max_items:32))
    in
    object_
      (F.required "eligible" count
       ++ F.required "excluded" count
       ++ F.required "exclusions" (dictionary count ~max_items:64 ~max_key_bytes:96)
       ++ F.required "omitted_items" count
       ++ F.required "items" (list item ~max_items:100))
  in
  let preview =
    object_
      (F.required "status" (text ~max_bytes:64)
       ++ F.required "cutoff_unix_ms" bytes
       ++ F.required "history_pressure" boolean
       ++ F.required "ticket_pressure" boolean
       ++ F.required "source_available_bytes" (nullable bytes)
       ++ F.required "destination_available_bytes" (nullable bytes)
       ++ F.required "reserve_bytes" bytes
       ++ F.required "same_device" (nullable boolean)
       ++ F.required "history_candidates" (observations session_id)
       ++ F.required "ticket_candidates" (observations ticket_id)
       ++ F.required
            "selected_sessions"
            (list session_id ~max_items:Ticket_retention.max_cohort)
       ++ F.required
            "selected_tickets"
            (list ticket_id ~max_items:Ticket_retention.max_cohort)
       ++ F.required "estimated_history_commits" count
       ++ F.required "estimated_history_metadata_bytes" bytes
       ++ F.required "estimated_source_reclaimable_bytes" bytes
       ++ F.required "estimated_device_reclaimable_bytes" (nullable bytes)
       ++ F.required "estimated_copy_bytes" bytes
       ++ F.required "ticket_archive_bytes" bytes)
  in
  let archive =
    object_
      (F.required "version" (literal "1")
       ++ F.required
            "workspace_id"
            (Coordination_wire.id Id.Workspace.of_string Id.Workspace.to_string)
       ++ F.required
            "ticket"
            (json ~max_bytes:Ticket_retention.max_archive_bytes ~max_depth:64))
  in
  let method_ name summary mode request response =
    Api_method.Packed.Pack (Api_method.create ~name ~summary ~mode ~request ~response)
  in
  [ method_
      "workspace.retention_configure"
      "Set local archive policy and retain pins."
      Mutation
      (object_ (Fields.required "policy" Retention_policy.codec))
      Retention_control.codec
  ; method_
      "workspace.retention_preview"
      "Inspect archive candidates and exclusions."
      Read
      empty
      preview
  ; method_
      "workspace.retention_status"
      "Read retention policy and the last maintenance job."
      Read
      empty
      Retention_control.codec
  ; method_
      "workspace.retention_run"
      "Queue one bounded maintenance job."
      Mutation
      empty
      Retention_control.job_codec
  ; method_
      "workspace.ticket_archive"
      "Read a verified archived ticket projection."
      Read
      (object_ (Fields.required "ticket_id" ticket_id))
      archive
  ]
;;
