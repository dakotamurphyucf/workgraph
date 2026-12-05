open Core

type direction =
  | Before
  | After
  | Around
[@@deriving sexp, equal]

let get capture ref_ =
  Result.map (Session_store.Capture.event capture ref_) ~f:History_wire.event_json
;;

let read capture ~session ~anchor ~direction ~limit ~max_bytes =
  Json.decode (fun () ->
    if limit < 1 || limit > 100 || max_bytes < 4096 || max_bytes > 1024 * 1024
    then
      Json.fail
        Invalid_argument
        "history read requires limit 1..100 and budget 4KiB..1MiB";
    if anchor < 0 then Json.fail Invalid_argument "negative history anchor";
    if not (Session_store.Capture.has_session capture session)
    then Json.fail Not_found "session not found";
    let upper_bound = Session_store.Capture.upper_bound capture ~session in
    if anchor > upper_bound
    then Json.fail Invalid_argument "history anchor outside capture";
    let first, step, available =
      match direction with
      | After -> anchor + 1, 1, upper_bound - anchor
      | Before -> anchor - 1, -1, Int.max 0 (anchor - 1)
      | Around ->
        let first = Int.max 1 (anchor - (limit / 2)) in
        first, 1, upper_bound - first + 1
    in
    let count = Int.min limit available in
    let captured = Session_store.Capture.to_json capture in
    let render items has_more next_anchor omitted =
      Json.obj
        [ "capture", captured
        ; "session_id", Session_id.jsonaf_of_t session
        ; "through", Json.int upper_bound
        ; "items", `Array items
        ; ("has_more", if has_more then `True else `False)
        ; "next_anchor", Json.int next_anchor
        ; "omitted_for_budget", Json.int omitted
        ]
    in
    (* Project the fixed envelope once. An item's canonical length, a comma
       after the first item, and the decimal anchor are the only varying bytes
       in the trial response. The final response is also checked below. *)
    let fixed = Api_response.encoded_size History (render [] true 0 0) - 1 in
    let rec fit index items_bytes acc last =
      if index = count
      then render (List.rev acc) (available > count) last 0
      else (
        let sequence = first + (step * index) in
        let event =
          Session_store.Capture.event_at capture ~session ~sequence |> Option.value_exn
        in
        let item = History_wire.event_json event in
        let bytes =
          items_bytes + String.length (Json.canonical item) + Bool.to_int (index > 0)
        in
        if fixed + bytes + String.length (Int.to_string sequence) > max_bytes
        then
          if index = 0
          then
            Json.fail Blocked "one event metadata exceeds read budget; increase max_bytes"
          else render (List.rev acc) true last (count - index)
        else fit (index + 1) bytes (item :: acc) sequence)
    in
    let result = fit 0 0 [] anchor in
    if Api_response.encoded_size History result > max_bytes
    then Json.fail Blocked "history read metadata exceeds budget; increase max_bytes";
    result)
;;
