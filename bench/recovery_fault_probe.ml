(* Exercise the native Store APIs with fixed identities and timestamps so a
   retry can encounter the same transaction or batch materialized on disk.
   This executable is driven by recovery_faults.py and the POSIX fault shim. *)
open Core
open Workgraph

let workspace = Id.Workspace.of_string "proof" |> Disk.unwrap
let actor = Id.Actor.of_string "operator" |> Disk.unwrap
let resource = Id.Resource.of_string "fixture" |> Disk.unwrap
let resource_key = "operator:resource-put"
let resource_text = "interrupted resource publication"
let request_hash = Json.hash resource_text

let observe result =
  match result with
  | Ok json -> printf "ok %s\n%!" (Json.canonical json)
  | Error problem ->
    printf "error %s\n%!" (Sexp.to_string (Problem.sexp_of_kind problem.Problem.kind))
;;

let session = Session_id.of_string "history-proof" |> Disk.unwrap
let child = Session_id.of_string "child-proof" |> Disk.unwrap
let history_payload = "inherited history needle payload"
let history_text = "distinct searchable text"
let history_key = "operator:append"

let arm fs =
  Option.iter (Sys.getenv "WG_FAULT_ARM") ~f:(fun arm ->
    Eio.Path.save ~create:(`Exclusive 0o600) Eio.Path.(fs / arm) "armed")
;;

let planning_write fs store state ~key ~request_hash command =
  let open Result.Let_syntax in
  match%bind Store.lookup_receipt store ~key with
  | Some receipt when String.equal receipt.request_hash request_hash ->
    Ok receipt.response
  | Some _ -> Error (Problem.create Idempotency_conflict "mutation ID reused")
  | None ->
    let%bind prepared =
      State.prepare state command ~actor ~timestamp:"2025-01-01T00:00:00Z"
    in
    arm fs;
    Store.commit store ~prepared ~key ~request_hash
;;

let history_operation fs journal mode =
  match mode with
  | "h_open" | "h_open_child" ->
    let open Result.Let_syntax in
    let key =
      if String.equal mode "h_open_child" then "operator:append-child" else history_key
    in
    let%map receipt = Session_store.lookup_receipt journal ~key ~request_hash in
    Option.value receipt ~default:`Null
  | "h_create" | "h_fork" ->
    let fork = String.equal mode "h_fork" in
    let parent =
      if fork
      then Some (Session.Event_ref.create ~session ~sequence:1 |> Disk.unwrap)
      else None
    in
    let metadata =
      Session.create
        ~workspace
        ~id:(if fork then child else session)
        ~title:"History proof"
        ~actor
        ?parent
        ~created_at_unix_ms:1L
        ~scopes:[]
        ()
      |> Disk.unwrap
    in
    arm fs;
    Session_store.create
      journal
      metadata
      ~key:(if fork then "operator:history-fork" else "operator:history")
      ~request_hash
  | _ ->
    let existing =
      Session_event.Blob_ref.create
        ~digest:(Json.hash history_payload)
        ~size_bytes:(String.length history_payload)
      |> Disk.unwrap
    in
    let open Session_event.Content in
    let payload, searchable_text, attachments, session, key =
      match mode with
      | "h_inline" | "h_rotate" ->
        Inline history_payload, Inline history_text, [], session, history_key
      | "h_ref" -> Blob existing, Inline history_text, [], session, history_key
      | "h_search" -> Inline history_text, Blob existing, [], session, history_key
      | "h_attachment" ->
        Inline history_text, Inline history_text, [ existing ], session, history_key
      | "h_inherit" ->
        ( Inline history_payload
        , Blob existing
        , [ existing ]
        , child
        , "operator:append-child" )
      | _ -> failwith "unknown History operation"
    in
    let input =
      Session_event.Input.create
        ~client_id:"event"
        ~role:"user"
        ~kind:"message"
        ~phase:"completed"
        ~payload
        ~searchable_text
        ~attachments
        ()
      |> Disk.unwrap
    in
    arm fs;
    Session_store.append
      journal
      ~session
      ~actor
      ~now_unix_ms:2L
      ~inputs:[ input ]
      ~key
      ~request_hash
      ()
;;

let () =
  match Sys.get_argv () with
  | [| _; mode; root |] ->
    Eio_main.run (fun env ->
      Eio.Switch.run (fun sw ->
        let fs = (Eio.Stdenv.fs env :> Eio.Fs.dir_ty Eio.Path.t) in
        if String.equal mode "create"
        then
          Store.create
            ~fs
            ~root
            ~workspace
            ~name:"Durability proof"
            ~creation_token:request_hash
          |> Result.map ~f:(fun () -> Json.obj [])
          |> observe
        else (
          let result =
            let open Result.Let_syntax in
            let%bind store, state = Store.open_existing ~sw ~fs ~root in
            Exn.protect
              ~finally:(fun () -> Store.close store)
              ~f:(fun () ->
                match mode with
                | "open" ->
                  let%map receipt = Store.lookup_receipt store ~key:resource_key in
                  Option.value_map receipt ~default:`Null ~f:(fun receipt ->
                    receipt.response)
                | "seed" ->
                  let command =
                    Domain_command.Comment_add
                      { id = Some (Id.Comment.of_string "seed" |> Disk.unwrap)
                      ; target = Entity_ref.Workspace
                      ; reply_to = None
                      ; kind = Discussion.Kind.Comment
                      ; body = "Previously published"
                      }
                  in
                  planning_write
                    fs
                    store
                    state
                    ~key:"operator:seed"
                    ~request_hash:(Json.hash "seed")
                    command
                | "commit" | "publish" | "publish-history-blob" ->
                  let content =
                    if String.equal mode "publish-history-blob"
                    then history_payload
                    else resource_text
                  in
                  let command =
                    if not (String.equal mode "commit")
                    then
                      Domain_command.Resource_publish
                        { id = resource
                        ; expected_revision = 0
                        ; title = "Proof"
                        ; filename = "fixture.txt"
                        ; mime_type = "text/plain"
                        ; digest = Json.hash content
                        ; size_bytes = String.length content
                        }
                    else
                      Domain_command.Resource_put
                        { id = resource
                        ; expected_revision = 0
                        ; title = Some "Proof"
                        ; text = resource_text
                        ; filename = None
                        ; mime_type = None
                        }
                  in
                  planning_write
                    fs
                    store
                    state
                    ~key:resource_key
                    ~request_hash:(Json.hash (mode ^ ":" ^ content))
                    command
                | "h_rotate" ->
                  (* The enclosing Store owns the workspace lock. No other
                     writer uses its journal during this isolated probe. *)
                  let%bind journal =
                    Session_store.For_testing.open_existing
                      ~segment_limit_bytes:1
                      ~fs
                      ~root
                      ~workspace
                  in
                  history_operation fs journal mode
                | mode when String.is_prefix mode ~prefix:"h_" ->
                  Store.with_history store ~f:(fun journal ->
                    history_operation fs journal mode)
                | _ -> failwith "unknown recovery probe operation")
          in
          observe result)))
  | _ -> failwith "usage: recovery_fault_probe OPERATION ABSOLUTE_ROOT"
;;
