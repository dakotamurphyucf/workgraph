open Core

type t =
  { through : int
  ; digest : string
  }
[@@deriving equal]

let through t = t.through
let digest t = t.digest
let initial_digest = Json.hash "workgraph-feed-lineage-v1"

let encode_event ~next event =
  if Json.integer (Json.field event "revision") <> next
  then Json.fail Corrupt_store "audit prefix revisions are not contiguous";
  Json.canonical event
;;

let extend_digest ~previous bytes =
  Digestif.SHA256.(digestv_string [ previous; bytes ] |> to_hex)
;;

let validate_capture ~through ~checkpoint =
  if through < 0 then Json.fail Invalid_argument "negative capture revision";
  Option.iter checkpoint ~f:(fun n ->
    if n < 0 || n > through then Json.fail Invalid_argument "checkpoint outside capture")
;;

let with_checkpoint activity ~through ~checkpoint =
  Json.decode (fun () ->
    validate_capture ~through ~checkpoint;
    let rec fold entries ~next ~digest ~observed =
      if next > through
      then { through; digest }, observed
      else (
        match entries with
        | [] -> Json.fail Corrupt_store "audit prefix unavailable"
        | event :: rest ->
          let bytes = encode_event ~next event in
          let digest = extend_digest ~previous:digest bytes in
          let observed =
            if Option.exists checkpoint ~f:(Int.equal next) then Some digest else observed
          in
          fold rest ~next:(next + 1) ~digest ~observed)
    in
    fold
      (List.rev activity)
      ~next:1
      ~digest:initial_digest
      ~observed:
        (if Option.exists checkpoint ~f:(Int.equal 0) then Some initial_digest else None))
;;

let of_activity activity ~through =
  Result.map (with_checkpoint activity ~through ~checkpoint:None) ~f:fst
;;

type capture = t

module Index = struct
  type t =
    { tip : capture
    ; entries : (string * Jsonaf.t) Int.Map.t
    }

  let empty = { tip = { through = 0; digest = initial_digest }; entries = Int.Map.empty }
  let revision t = t.tip.through

  let append_with_size t ~event =
    Json.decode (fun () ->
      let through = revision t + 1 in
      let bytes = encode_event ~next:through event in
      let digest = extend_digest ~previous:t.tip.digest bytes in
      ( { tip = { through; digest }
        ; entries = Map.set t.entries ~key:through ~data:(digest, event)
        }
      , String.length bytes ))
  ;;

  let append t ~event = Result.map (append_with_size t ~event) ~f:fst

  let digest_at t through =
    if through = revision t
    then t.tip.digest
    else if through = 0
    then initial_digest
    else (
      match Map.find t.entries through with
      | Some (digest, _) -> digest
      | None -> Json.fail Corrupt_store "audit prefix unavailable")
  ;;

  let with_checkpoint t ~through ~checkpoint =
    Json.decode (fun () ->
      validate_capture ~through ~checkpoint;
      let digest = digest_at t through in
      { through; digest }, Option.map checkpoint ~f:(digest_at t))
  ;;

  let entries t ~after ~through =
    if after >= through
    then Sequence.empty
    else
      Map.to_sequence
        t.entries
        ~keys_greater_or_equal_to:(after + 1)
        ~keys_less_or_equal_to:through
      |> Sequence.map ~f:(fun (_, (_, event)) -> event)
  ;;
end
