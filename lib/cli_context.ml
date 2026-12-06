open Core

type t =
  { endpoint : Client.endpoint
  ; workspace_id : string
  ; actor_id : string option
  ; run_id : string option
  ; request_directory : string option
  }

let endpoint t = t.endpoint

let socket t =
  match t.endpoint with
  | Unix_socket socket -> socket
  | Ssh _ | Https _ -> Json.fail Invalid_argument "remote context has no local socket"
;;

let request_directory t = t.request_directory

let of_json value =
  Json.decode (fun () ->
    Json.fields
      value
      ~allowed:
        [ "socket"
        ; "ssh"
        ; "ssh_config"
        ; "url"
        ; "token_file"
        ; "workspace_id"
        ; "actor_id"
        ; "run_id"
        ; "request_directory"
        ];
    let ssh = Json.optional value "ssh" in
    let socket = Json.optional value "socket" in
    let config = Option.map (Json.optional value "ssh_config") ~f:Json.text in
    let url = Json.optional value "url" in
    let token_file = Option.map (Json.optional value "token_file") ~f:Json.text in
    let endpoint =
      match socket, ssh, url with
      | Some value, None, None ->
        let socket = Json.text value in
        Platform.validate_socket_path socket |> Disk.unwrap;
        Client.Unix_socket socket
      | None, Some value, None ->
        Ssh (Ssh_endpoint.of_string ?config (Json.text value) |> Disk.unwrap)
      | None, None, Some value ->
        Https (Http_endpoint.of_string ?token_file (Json.text value) |> Disk.unwrap)
      | _ ->
        Json.fail Invalid_argument "context requires exactly one of socket, ssh or url"
    in
    if Option.is_some config && Option.is_none ssh
    then Json.fail Invalid_argument "context ssh_config requires ssh";
    if Option.is_some token_file && Option.is_none url
    then Json.fail Invalid_argument "context token_file requires url";
    let workspace_id =
      Json.field value "workspace_id"
      |> Id.Workspace.t_of_jsonaf
      |> Id.Workspace.to_string
    in
    let actor_id =
      Option.map (Json.optional value "actor_id") ~f:(fun value ->
        Id.Actor.t_of_jsonaf value |> Id.Actor.to_string)
    in
    let run_id =
      Option.map (Json.optional value "run_id") ~f:(fun v ->
        Id.Run.t_of_jsonaf v |> Id.Run.to_string)
    in
    if Option.is_some run_id && Option.is_none actor_id
    then
      Json.fail Invalid_argument "observer context cannot specify run_id without actor_id";
    let request_directory =
      Option.map (Json.optional value "request_directory") ~f:(fun v ->
        let path = Json.text v in
        Disk.absolute path;
        path)
    in
    { endpoint; workspace_id; actor_id; run_id; request_directory })
;;

let to_json t =
  let endpoint =
    match t.endpoint with
    | Unix_socket socket -> [ "socket", Json.string socket ]
    | Ssh ssh ->
      ("ssh", Json.string (Ssh_endpoint.to_string ssh))
      :: Option.to_list
           (Option.map (Ssh_endpoint.config ssh) ~f:(fun path ->
              "ssh_config", Json.string path))
    | Https endpoint ->
      ("url", Json.string (Http_endpoint.to_string endpoint))
      :: Option.to_list
           (Option.map (Http_endpoint.token_file endpoint) ~f:(fun path ->
              "token_file", Json.string path))
  in
  Json.obj
    (endpoint
     @ [ "workspace_id", Json.string t.workspace_id ]
     @ Option.to_list (Option.map t.actor_id ~f:(fun v -> "actor_id", Json.string v))
     @ Option.to_list (Option.map t.run_id ~f:(fun v -> "run_id", Json.string v))
     @ Option.to_list
         (Option.map t.request_directory ~f:(fun v -> "request_directory", Json.string v))
    )
;;

let apply t ~method_ ~fields =
  let allowed =
    match Api_catalog.find method_ with
    | Some (Api_method.Packed.Pack descriptor) ->
      let fields =
        Api_codec.field_names (Api_method.request_codec descriptor) |> Option.value_exn
      in
      (match Api_method.mode descriptor with
       | Read ->
         if
           List.mem
             [ "transaction.preflight"; "upload.status" ]
             method_
             ~equal:String.equal
         then fields
         else List.filter fields ~f:(String.equal "workspace_id")
       | Write | Mutation -> fields)
    | None ->
      (match method_ with
       | "resource.upload" -> [ "workspace_id"; "actor_id"; "run_id" ]
       | "resource.download" -> [ "workspace_id" ]
       | _ -> [])
  in
  let defaults =
    [ "workspace_id", Json.string t.workspace_id ]
    @ Option.to_list (Option.map t.actor_id ~f:(fun v -> "actor_id", Json.string v))
    @ Option.to_list (Option.map t.run_id ~f:(fun v -> "run_id", Json.string v))
  in
  if
    Option.is_none t.actor_id
    && List.mem allowed "actor_id" ~equal:String.equal
    && not (List.Assoc.mem fields "actor_id" ~equal:String.equal)
  then
    Json.fail
      Invalid_argument
      "observer context has no write actor; supply --actor-id explicitly (observer \
       defaults are not an authorization boundary)";
  fields
  @ List.filter defaults ~f:(fun (key, _) ->
    List.mem allowed key ~equal:String.equal
    && not (List.Assoc.mem fields key ~equal:String.equal))
;;

let load ~fs path =
  Local_file.protect ~operation:"load context" ~path (fun () ->
    Disk.absolute path;
    Local_file.read Eio.Path.(fs / path) ~operation:"load context"
    |> Json.parse
    |> Disk.unwrap
    |> of_json
    |> Disk.unwrap)
;;

let apply_self context ~method_ ~fields =
  Json.decode (fun () ->
    let selector =
      match method_ with
      | "inbox.read"
      | "inbox.wait"
      | "inbox.ack"
      | "request.list"
      | "request.acknowledge"
      | "request.accept" -> "recipient"
      | "run.get"
      | "run.transition"
      | "run.observe"
      | "run.link_session"
      | "reservation.acquire"
      | "reservation.paths.acquire" -> "target_run_id"
      | _ ->
        Json.fail
          Invalid_argument
          ("--self is unsupported for " ^ method_ ^ "; supply explicit selectors")
    in
    if List.Assoc.mem fields selector ~equal:String.equal
    then fields
    else (
      let context =
        match context with
        | Some context -> context
        | None ->
          Json.fail
            Invalid_argument
            ("--self for "
             ^ method_
             ^ " requires --context; supply an explicit "
             ^ selector
             ^ " instead")
      in
      let value =
        match selector with
        | "recipient" ->
          (match context.actor_id with
           | Some actor ->
             Json.obj [ "kind", Json.string "actor"; "id", Json.string actor ]
           | None ->
             Json.fail
               Invalid_argument
               "--self requires actor_id in context; supply explicit recipient instead")
        | "target_run_id" ->
          (match context.run_id with
           | Some run -> Json.string run
           | None ->
             Json.fail
               Invalid_argument
               ("--self for "
                ^ method_
                ^ " requires run_id in --context; supply --target-run-id instead"))
        | _ -> assert false
      in
      fields @ [ selector, value ]))
;;

let save t ~fs ~random path =
  Local_file.protect ~operation:"save context" ~path (fun () ->
    Disk.absolute path;
    let bytes = Cstruct.create 32 in
    Eio.Flow.read_exact random bytes;
    let directory = Eio.Path.(fs / Filename.dirname path) in
    let temporary =
      Eio.Path.(directory / (".context-" ^ Json.hash (Cstruct.to_string bytes) ^ ".tmp"))
    in
    Disk.write_new temporary (Json.canonical (to_json t));
    Exn.protect
      ~f:(fun () ->
        Local_file.link_exclusive
          ~src:temporary
          ~dst:Eio.Path.(fs / path)
          ~operation:"save context";
        Platform.sync_directory directory)
      ~finally:(fun () ->
        Eio.Cancel.protect (fun () ->
          Eio.Path.unlink temporary;
          Platform.sync_directory directory)))
;;
