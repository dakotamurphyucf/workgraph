open Core

type t =
  { enabled : bool
  ; destination : string option
  ; high_percent : int
  ; low_percent : int
  ; min_age_days : int
  ; max_items : int
  ; max_bytes : int
  ; reserve_bytes : int64
  ; pinned_sessions : Session_id.Set.t
  ; pinned_tickets : Id.Ticket.Set.t
  }

let default =
  { enabled = false
  ; destination = None
  ; high_percent = 80
  ; low_percent = 65
  ; min_age_days = 30
  ; max_items = 32
  ; max_bytes = 128 * 1024 * 1024
  ; reserve_bytes = 1_073_741_824L
  ; pinned_sessions = Session_id.Set.empty
  ; pinned_tickets = Id.Ticket.Set.empty
  }
;;

let validate_destination =
  Option.iter ~f:(fun path ->
    if (not (Filename.is_absolute path)) || String.mem path '\000'
    then Json.fail Invalid_argument "retention destination must be an absolute directory";
    if String.length path > 4096
    then Json.fail Invalid_argument "retention destination exceeds 4096 bytes")
;;

let with_destination t destination =
  Json.decode (fun () ->
    validate_destination destination;
    { t with destination })
;;

let codec =
  let module F = Api_codec.Fields in
  let ( ++ ) = F.both in
  let pin_limit = 1024 in
  let session = Coordination_wire.id Session_id.of_string Session_id.to_string in
  let fields =
    F.required "enabled" Api_codec.boolean
    ++ F.optional "destination" (Api_codec.nullable (Api_codec.text ~max_bytes:4096))
    ++ F.optional "high_percent" (Api_codec.decimal ~max:100)
    ++ F.optional "low_percent" (Api_codec.decimal ~max:99)
    ++ F.optional "min_age_days" (Api_codec.decimal ~max:3650)
    ++ F.optional "max_items" (Api_codec.decimal ~max:Ticket_retention.max_cohort)
    ++ F.optional "max_bytes" (Api_codec.decimal ~max:(1024 * 1024 * 1024))
    ++ F.optional "reserve_bytes" (Api_codec.decimal64 ~max:Int64.max_value)
    ++ F.optional "pinned_sessions" (Api_codec.list session ~max_items:pin_limit)
    ++ F.optional
         "pinned_tickets"
         (Api_codec.list Coordination_wire.ticket ~max_items:pin_limit)
  in
  Api_codec.map
    (Api_codec.object_ fields)
    ~decode:
      (fun
        ( ( ( ( ( ((((enabled, destination), high_percent), low_percent), min_age_days)
                , max_items )
              , max_bytes )
            , reserve_bytes )
          , pinned_sessions )
        , pinned_tickets ) ->
      Json.decode (fun () ->
        let destination = Option.join destination in
        let high_percent = Option.value high_percent ~default:default.high_percent in
        let low_percent = Option.value low_percent ~default:default.low_percent in
        let min_age_days = Option.value min_age_days ~default:default.min_age_days in
        let max_items = Option.value max_items ~default:default.max_items in
        let max_bytes = Option.value max_bytes ~default:default.max_bytes in
        let reserve_bytes = Option.value reserve_bytes ~default:default.reserve_bytes in
        let pinned_sessions = Option.value pinned_sessions ~default:[] in
        let pinned_tickets = Option.value pinned_tickets ~default:[] in
        if low_percent <= 0 || low_percent >= high_percent
        then
          Json.fail Invalid_argument "retention requires 0 < low_percent < high_percent";
        if max_items = 0 || max_bytes = 0
        then Json.fail Invalid_argument "retention work budgets must be positive";
        validate_destination destination;
        if
          List.contains_dup pinned_sessions ~compare:Session_id.compare
          || List.contains_dup pinned_tickets ~compare:Id.Ticket.compare
        then Json.fail Invalid_argument "retention pins must have distinct IDs";
        { enabled
        ; destination
        ; high_percent
        ; low_percent
        ; min_age_days
        ; max_items
        ; max_bytes
        ; reserve_bytes
        ; pinned_sessions = Session_id.Set.of_list pinned_sessions
        ; pinned_tickets = Id.Ticket.Set.of_list pinned_tickets
        }))
    ~encode:(fun t ->
      ( ( ( ( ( ( ( ((t.enabled, Some t.destination), Some t.high_percent)
                  , Some t.low_percent )
                , Some t.min_age_days )
              , Some t.max_items )
            , Some t.max_bytes )
          , Some t.reserve_bytes )
        , Some (Set.to_list t.pinned_sessions) )
      , Some (Set.to_list t.pinned_tickets) ))
    ~description:
      "Bounded workspace retention policy with distinct pins and increasing watermarks."
;;

let cutoff_unix_ms t ~now_unix_ms =
  Int64.max 0L Int64.(now_unix_ms - (of_int t.min_age_days * 86_400_000L))
;;

type pressure =
  { history : bool
  ; tickets : bool
  }

let pressure t ~was_active meters =
  let threshold = if was_active then t.low_percent else t.high_percent in
  List.fold meters ~init:{ history = false; tickets = false } ~f:(fun result meter ->
    if Admission.percent_used meter < threshold
    then result
    else (
      match Admission.limit meter with
      | History_commits | History_batch_bytes -> { result with history = true }
      | Tickets -> { result with tickets = true }
      | Planning_commits
      | Planning_transaction_bytes
      | Planning_payload_bytes
      | Session_sequence
      | Projects
      | Milestones
      | Resources
      | Referenced_resource_bytes
      | Fact_keys
      | Fact_version_bytes
      | Active_uploads
      | Reserved_upload_bytes -> result))
;;
