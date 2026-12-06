open Core
open Workgraph

let content ~fs ~root bytes =
  let digest = Json.hash bytes in
  Disk.write_new Eio.Path.(fs / root / "blobs" / digest) bytes;
  let reference =
    Session_event.Blob_ref.create ~digest ~size_bytes:(String.length bytes) |> Disk.unwrap
  in
  Session_event.Content.Blob reference
;;

let input ?searchable_text ~payload client_id =
  Session_event.Input.create
    ~client_id
    ~role:"tool"
    ~kind:"tool_result"
    ~phase:"completed"
    ~payload
    ?searchable_text
    ~attachments:[]
    ()
  |> Disk.unwrap
;;
