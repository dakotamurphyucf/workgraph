open Core

module Exclusion = struct
  type t =
    | Already_cold
    | Nonterminal
    | Claimed
    | Active_attempt
    | Active_run
    | Active_session
    | Unknown_activity
    | Recent_activity
  [@@deriving sexp, equal]

  let name = function
    | Already_cold -> "already_cold"
    | Nonterminal -> "nonterminal"
    | Claimed -> "claimed"
    | Active_attempt -> "active_attempt"
    | Active_run -> "active_run"
    | Active_session -> "active_session"
    | Unknown_activity -> "unknown_activity"
    | Recent_activity -> "recent_activity"
  ;;
end

module Candidate = struct
  type t =
    { ticket : Id.Ticket.t
    ; revision : int
    ; updated_unix_ms : int64 option
    ; exclusions : Exclusion.t list
    }
  [@@deriving sexp]

  let create ~ticket ~revision ~updated_unix_ms ~exclusions =
    { ticket; revision; updated_unix_ms; exclusions }
  ;;

  let eligible t = List.is_empty t.exclusions

  let compare left right =
    let order =
      match left.updated_unix_ms, right.updated_unix_ms with
      | Some left, Some right -> Int64.compare left right
      | Some _, None -> -1
      | None, Some _ -> 1
      | None, None -> 0
    in
    if order = 0 then Id.Ticket.compare left.ticket right.ticket else order
  ;;

  let with_active_session t =
    if List.mem t.exclusions Active_session ~equal:Exclusion.equal
    then t
    else { t with exclusions = Active_session :: t.exclusions }
  ;;
end

module Entry = struct
  type t =
    { ticket : Id.Ticket.t
    ; revision : int
    ; cutoff_unix_ms : int64
    ; digest : string
    }
  [@@deriving sexp]

  let create ~ticket ~revision ~cutoff_unix_ms ~digest =
    Json.decode (fun () ->
      if revision <= 0
      then Json.fail Invalid_argument "archive ticket revision must be positive";
      if Int64.(cutoff_unix_ms < 0L)
      then Json.fail Invalid_argument "archive cutoff must be a nonnegative UTC timestamp";
      if
        String.length digest <> 64
        || not
             (String.for_all digest ~f:(fun c ->
                Char.is_digit c || Char.(c >= 'a' && c <= 'f')))
      then Json.fail Invalid_argument "archive digest requires lowercase SHA-256";
      { ticket; revision; cutoff_unix_ms; digest })
  ;;

  let codec =
    let module F = Api_codec.Fields in
    let ( ++ ) = F.both in
    let shape =
      Api_codec.object_
        (F.required
           "ticket_id"
           (Coordination_wire.id Id.Ticket.of_string Id.Ticket.to_string)
         ++ F.required "ticket_revision" Coordination_wire.positive
         ++ F.required "cutoff_unix_ms" (Api_codec.decimal64 ~max:Int64.max_value)
         ++ F.required "digest" (Api_codec.text ~max_bytes:64))
    in
    Api_codec.map
      shape
      ~decode:(fun (((ticket, revision), cutoff_unix_ms), digest) ->
        create ~ticket ~revision ~cutoff_unix_ms ~digest)
      ~encode:(fun t -> ((t.ticket, t.revision), t.cutoff_unix_ms), t.digest)
      ~description:
        "A content-addressed archive entry for an exact terminal ticket revision."
  ;;

  let jsonaf_of_t t =
    match Api_codec.encode codec t with
    | Ok value -> value
    | Error problem -> raise (Json.Decode_error problem)
  ;;

  let t_of_jsonaf json =
    match Api_codec.decode codec json with
    | Ok value -> value
    | Error problem -> raise (Json.Decode_error problem)
  ;;

  let t_of_sexp sexp =
    let { ticket; revision; cutoff_unix_ms; digest } = t_of_sexp sexp in
    match create ~ticket ~revision ~cutoff_unix_ms ~digest with
    | Ok value -> value
    | Error problem -> Sexplib.Conv.of_sexp_error problem.message sexp
  ;;
end

module Report = struct
  type t =
    { archived_tickets : int
    ; archive_bytes : int
    ; reclaimed_bytes : int
    ; workspace_revision : int
    }
  [@@deriving sexp_of]

  let create ~archived_tickets ~archive_bytes ~workspace_revision =
    { archived_tickets; archive_bytes; reclaimed_bytes = 0; workspace_revision }
  ;;

  let to_json t =
    Json.obj
      [ "archived_tickets", Json.int t.archived_tickets
      ; "archive_bytes", Json.int t.archive_bytes
      ; "reclaimed_bytes", Json.int t.reclaimed_bytes
      ; "workspace_revision", Json.int t.workspace_revision
      ]
  ;;
end

let max_cohort = 64
let max_archive_bytes = 4 * 1024 * 1024
let max_cohort_bytes = 16 * 1024 * 1024

let timestamp_ms timestamp =
  if not (String.is_suffix timestamp ~suffix:"Z")
  then None
  else (
    let timestamp = String.substr_replace_first timestamp ~pattern:"T" ~with_:" " in
    try
      let time = Time_ns.Alternate_sexp.t_of_sexp (Sexp.Atom timestamp) in
      let ns =
        Time_ns.to_span_since_epoch time |> Time_ns.Span.to_int63_ns |> Int63.to_int64
      in
      if Int64.(ns < 0L) then None else Some Int64.(ns / 1_000_000L)
    with
    | Sexplib.Conv.Of_sexp_error _ -> None)
;;
