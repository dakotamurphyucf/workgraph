open Core

type t =
  { identity : History_segment.identity
  ; end_offset : int
  ; marker : string
  }

let segment_name = "planning.journal.v1.wgs"
let marker_name = "planning.journal.v1.json"

let marker_bytes ~workspace ~base_head =
  Json.obj
    [ "version", Json.string "1"
    ; "workspace_id", Id.Workspace.jsonaf_of_t workspace
    ; "base_head_hash", Json.string (Json.hash base_head)
    ]
  |> Json.canonical
;;

let require_marker path expected =
  if not (String.equal (Disk.read path) expected)
  then Json.fail Corrupt_store "planning journal marker differs from its loose base"
;;

let require_empty_segment path =
  match History_segment.check_end path ~expected_end:0 with
  | Error { Problem.kind = Conflict; _ } ->
    Json.fail Corrupt_store "unmarked planning segment is not empty"
  | result -> Disk.unwrap result
;;

let recover ~root ~workspace ~base_head ~f =
  Disk.protect (fun () ->
    let marker_file = Eio.Path.(root / marker_name) in
    let segment = Eio.Path.(root / segment_name) in
    match
      Eio.Path.kind ~follow:false marker_file, Eio.Path.kind ~follow:false segment
    with
    | `Not_found, `Not_found -> None
    | `Not_found, `Regular_file ->
      require_empty_segment segment;
      None
    | `Regular_file, `Regular_file ->
      let marker = marker_bytes ~workspace ~base_head in
      require_marker marker_file marker;
      let identity = History_segment.identify segment |> Disk.unwrap in
      let end_offset =
        History_segment.recover ~profile:Planning ~identity segment ~f |> Disk.unwrap
      in
      Disk.sync_existing marker_file;
      Platform.sync_directory root;
      Some { identity; end_offset; marker }
    | _ ->
      Json.fail Corrupt_store "planning journal marker and segment are missing or unsafe")
;;

let activate ~root ~workspace ~base_head =
  Disk.protect (fun () ->
    let marker_file = Eio.Path.(root / marker_name) in
    (match Eio.Path.kind ~follow:false marker_file with
     | `Not_found -> ()
     | _ -> Json.fail Conflict "planning journal was activated externally");
    let segment = Eio.Path.(root / segment_name) in
    (match Eio.Path.kind ~follow:false segment with
     | `Not_found -> History_segment.create segment |> Disk.unwrap
     | `Regular_file ->
       require_empty_segment segment;
       Disk.sync_existing segment;
       Platform.sync_directory root
     | _ -> Json.fail Corrupt_store "expected a regular planning journal segment");
    let identity = History_segment.identify segment |> Disk.unwrap in
    let marker = marker_bytes ~workspace ~base_head in
    Disk.replace marker_file marker;
    { identity; end_offset = 0; marker })
;;

let check t ~root =
  Disk.protect (fun () ->
    require_marker Eio.Path.(root / marker_name) t.marker;
    History_segment.check_end
      ~identity:t.identity
      Eio.Path.(root / segment_name)
      ~expected_end:t.end_offset
    |> Disk.unwrap)
;;

let append t ~root entries =
  Disk.protect (fun () ->
    require_marker Eio.Path.(root / marker_name) t.marker;
    let locations, end_offset =
      History_segment.append
        ~profile:Planning
        ~identity:t.identity
        Eio.Path.(root / segment_name)
        ~expected_end:t.end_offset
        entries
      |> Disk.unwrap
    in
    { t with end_offset }, locations)
;;
