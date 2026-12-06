open Core

type checkpoint =
  { digest : string
  ; length : int
  }

type retired =
  { segment : int
  ; source_checkpoint : string option
  ; source : checkpoint
  ; manifest : string
  }

type t =
  { destination : string
  ; manifests : string Session_id.Map.t
  ; blobs : String.Set.t
  ; checkpoints : checkpoint Int.Map.t
  ; retired : retired list
  }

let marker = "history/retention.v1.json"
let checkpoint_path checkpoint = "history/checkpoints/" ^ checkpoint.digest ^ ".wgs"
let sessions t = Map.key_set t.manifests

let archive_path ~workspace ~relative =
  let directory = "workgraph-" ^ Id.Workspace.to_string workspace in
  if String.is_empty relative then directory else directory ^ "/" ^ relative
;;

let encode t ~workspace =
  Json.canonical
    (Json.obj
       [ "version", Json.string "1"
       ; "workspace_id", Id.Workspace.jsonaf_of_t workspace
       ; "destination", Json.string t.destination
       ; ( "sessions"
         , `Array
             (Map.to_alist t.manifests
              |> List.map ~f:(fun (id, digest) ->
                Json.obj
                  [ "session_id", Session_id.jsonaf_of_t id
                  ; "manifest", Json.string digest
                  ])) )
       ; "blobs", `Array (Set.to_list t.blobs |> List.map ~f:Json.string)
       ; ( "checkpoints"
         , `Array
             (Map.to_alist t.checkpoints
              |> List.map ~f:(fun (number, checkpoint) ->
                Json.obj
                  [ "segment", Json.int number
                  ; "digest", Json.string checkpoint.digest
                  ; "length", Json.int checkpoint.length
                  ])) )
       ; ( "retired"
         , `Array
             (List.map t.retired ~f:(fun retired ->
                Json.obj
                  [ "segment", Json.int retired.segment
                  ; ( "source_checkpoint"
                    , Option.value_map
                        retired.source_checkpoint
                        ~default:`Null
                        ~f:Json.string )
                  ; "digest", Json.string retired.source.digest
                  ; "length", Json.int retired.source.length
                  ; "manifest", Json.string retired.manifest
                  ])) )
       ])
;;

let digest text =
  let text = Json.text text in
  ignore
    (Session_event.Blob_ref.create ~digest:text ~size_bytes:0 |> Disk.unwrap
     : Session_event.Blob_ref.t);
  text
;;

let file entry =
  let digest = digest (Json.field entry "digest") in
  let length = Json.integer (Json.field entry "length") in
  if length <= 0 || length > 1024 * 1024 * 1024
  then Json.fail Corrupt_store "invalid cold history segment bounds";
  { digest; length }
;;

let segment entry =
  let number = Json.integer (Json.field entry "segment") in
  if number < 0 then Json.fail Corrupt_store "invalid cold history segment number";
  number
;;

let decode bytes ~workspace =
  Json.decode (fun () ->
    let json = Json.parse bytes |> Disk.unwrap in
    let destination = Json.text (Json.field json "destination") in
    Disk.absolute destination;
    let manifests =
      Json.field json "sessions"
      |> Json.list
      |> List.map ~f:(fun entry ->
        ( Session_id.t_of_jsonaf (Json.field entry "session_id")
        , digest (Json.field entry "manifest") ))
      |> Session_id.Map.of_alist_or_error
      |> function
      | Ok manifests -> manifests
      | Error _ -> Json.fail Corrupt_store "duplicate cold history session manifest"
    in
    let blobs =
      Json.field json "blobs" |> Json.list |> List.map ~f:digest |> String.Set.of_list
    in
    let checkpoints =
      Json.field json "checkpoints"
      |> Json.list
      |> List.map ~f:(fun entry -> segment entry, file entry)
      |> Int.Map.of_alist_or_error
      |> function
      | Ok checkpoints -> checkpoints
      | Error _ -> Json.fail Corrupt_store "duplicate cold history checkpoint segment"
    in
    let retired =
      Json.field json "retired"
      |> Json.list
      |> List.map ~f:(fun entry ->
        let segment = segment entry in
        let source = file entry in
        let source_checkpoint =
          match Json.field entry "source_checkpoint" with
          | `Null -> None
          | value -> Some (digest value)
        in
        let checkpoint = Map.find checkpoints segment in
        if
          (not
             (Option.exists checkpoint ~f:(fun checkpoint ->
                not (String.equal source.digest checkpoint.digest))))
          || (not (Option.for_all source_checkpoint ~f:(String.equal source.digest)))
          || (Option.is_some source_checkpoint
              && Map.exists checkpoints ~f:(fun (checkpoint : checkpoint) ->
                String.equal source.digest checkpoint.digest))
        then Json.fail Corrupt_store "retired history source has no distinct checkpoint";
        { segment
        ; source_checkpoint
        ; source
        ; manifest = digest (Json.field entry "manifest")
        })
    in
    let t = { destination; manifests; blobs; checkpoints; retired } in
    if not (String.equal bytes (encode t ~workspace))
    then
      Json.fail Corrupt_store "cold history catalog differs from its canonical inventory";
    t)
;;
