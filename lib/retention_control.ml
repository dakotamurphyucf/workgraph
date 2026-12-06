open Core

type phase =
  | Queued
  | Completed
  | Failed
[@@deriving equal]

type cohort =
  { sessions : Session_id.Set.t
  ; tickets : int Id.Ticket.Map.t
  }

type job =
  { id : string
  ; actor : Id.Actor.t
  ; automatic : bool
  ; phase : phase
  ; cohort : cohort option
  ; result : Jsonaf.t
  }

type t =
  { policy : Retention_policy.t
  ; job : job option
  }

let default = { policy = Retention_policy.default; job = None }

module F = Api_codec.Fields

let ( ++ ) = F.both
let session_id = Coordination_wire.id Session_id.of_string Session_id.to_string
let ticket_id = Coordination_wire.id Id.Ticket.of_string Id.Ticket.to_string

let cohort_codec =
  let tickets =
    Api_codec.object_
      (F.required "ticket_id" ticket_id
       ++ F.required "revision" Coordination_wire.positive)
  in
  Api_codec.map
    (Api_codec.object_
       (F.required
          "sessions"
          (Api_codec.list session_id ~max_items:Ticket_retention.max_cohort)
        ++ F.required
             "tickets"
             (Api_codec.list tickets ~max_items:Ticket_retention.max_cohort)))
    ~decode:(fun (sessions, tickets) ->
      Json.decode (fun () ->
        if List.contains_dup sessions ~compare:Session_id.compare
        then Json.fail Invalid_argument "repeated archive session";
        let tickets =
          match Id.Ticket.Map.of_alist tickets with
          | `Ok m -> m
          | `Duplicate_key _ -> Json.fail Invalid_argument "repeated archive ticket"
        in
        { sessions = Session_id.Set.of_list sessions; tickets }))
    ~encode:(fun t -> Set.to_list t.sessions, Map.to_alist t.tickets)
    ~description:"Stable IDs and ticket revisions selected before archiving begins."
;;

let job_codec =
  let phase =
    Api_codec.enum
      [ "queued", Queued; "completed", Completed; "failed", Failed ]
      ~equal:equal_phase
  in
  Api_codec.map
    (Api_codec.object_
       (F.required "id" (Api_codec.text ~max_bytes:96)
        ++ F.required
             "actor_id"
             (Coordination_wire.id Id.Actor.of_string Id.Actor.to_string)
        ++ F.required "automatic" Api_codec.boolean
        ++ F.required "phase" phase
        ++ F.optional "cohort" cohort_codec
        ++ F.required "result" (Api_codec.json ~max_bytes:(256 * 1024) ~max_depth:32)))
    ~decode:(fun (((((id, actor), automatic), phase), cohort), result) ->
      if String.is_empty id
      then Error (Problem.create Invalid_argument "empty retention job identity")
      else Ok { id; actor; automatic; phase; cohort; result })
    ~encode:(fun j -> ((((j.id, j.actor), j.automatic), j.phase), j.cohort), j.result)
    ~description:
      "Durable maintenance job. Its result records completion or the reason maintenance \
       stopped."
;;

let codec =
  Api_codec.map
    (Api_codec.object_
       (F.required "policy" Retention_policy.codec
        ++ F.required "job" (Api_codec.nullable job_codec)))
    ~decode:(fun (policy, job) -> Ok { policy; job })
    ~encode:(fun t -> t.policy, t.job)
    ~description:"Local archive policy and the latest maintenance job."
;;

let job_json j = Api_codec.encode job_codec j |> Disk.unwrap
let to_json t = Api_codec.encode codec t |> Disk.unwrap
let of_json value = Api_codec.decode codec value |> Disk.unwrap
