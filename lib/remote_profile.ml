open Core

type t =
  { socket : string
  ; authority : Remote_authority.t
  ; workspace : Id.Workspace.t
  ; actor : Id.Actor.t
  ; admin : bool
  ; methods : String.Set.t
  }

let workspace_admin =
  String.Set.of_list
    [ "workspace.open"
    ; "workspace.close"
    ; "workspace.archive"
    ; "workspace.update"
    ; "actor.put"
    ; "allocation.pool_put"
    ; "allocation.ticket_policy_put"
    ; "acceptance.policy.put"
    ; "review.policy.put"
    ; "run.budget_put"
    ; "subscription.put"
    ; "team.put"
    ; "reservation.recover"
    ; "reservation.path.recover"
    ; "ticket.recover"
    ; "ticket.reassign"
    ]
;;

let supported name =
  match name with
  | "initialize" | "workspace.open" | "workspace.close" | "workspace.receipt" -> true
  | "template.instantiate" -> false
  | _ ->
    Option.is_none (Administration_api.request_codec ~method_:name)
    && Option.value_map (Api_catalog.request_fields name) ~default:false ~f:(fun fields ->
      List.mem fields "workspace_id" ~equal:String.equal)
;;

let of_json json =
  Json.decode (fun () ->
    Json.fields
      json
      ~allowed:[ "socket"; "authority"; "workspace_id"; "actor_id"; "admin"; "methods" ];
    let get = Json.field json in
    let socket = Json.text (get "socket") in
    Platform.validate_socket_path socket |> Disk.unwrap;
    let authority =
      Remote_authority.of_string (Json.text (get "authority")) |> Disk.unwrap
    in
    let admin =
      match get "admin" with
      | `True -> true
      | `False -> false
      | _ -> Json.fail Invalid_argument "remote profile admin requires a boolean"
    in
    let methods = List.map (Json.list (get "methods")) ~f:Json.text in
    if List.is_empty methods || List.contains_dup methods ~compare:String.compare
    then
      Json.fail Invalid_argument "remote profile requires a unique, nonempty method list";
    List.iter methods ~f:(fun name ->
      if not (supported name)
      then
        Json.fail
          Invalid_argument
          ("method is unavailable over this remote endpoint: " ^ name);
      if Set.mem workspace_admin name && not admin
      then Json.fail Invalid_argument ("method requires workspace admin: " ^ name));
    { socket
    ; authority
    ; workspace = Id.Workspace.t_of_jsonaf (get "workspace_id")
    ; actor = Id.Actor.t_of_jsonaf (get "actor_id")
    ; admin
    ; methods = String.Set.of_list methods
    })
;;

let read_operator_file ~max_bytes ~fs path =
  Disk.absolute path;
  let path = Eio.Path.(fs / path) in
  let stat = Eio.Path.stat ~follow:false path in
  if
    (not (Int.equal (stat.perm land 0o022) 0))
    || not
         (Int64.equal stat.uid 0L
          || Int64.equal stat.uid (Int64.of_int (Platform.effective_user_id ())))
  then
    Json.fail
      Invalid_argument
      "remote profile requires root or service-account ownership and no group or other \
       write access";
  Local_file.read ~max_bytes ~operation:"read remote configuration" path
;;

let load ~fs path =
  read_operator_file ~max_bytes:65536 ~fs path
  |> Json.parse
  |> Disk.unwrap
  |> of_json
  |> Disk.unwrap
;;

let deny () = Json.fail Blocked "request is outside the Workgraph remote credential scope"

let authorize_method t name =
  if (not (Set.mem t.methods name)) || ((not t.admin) && Set.mem workspace_admin name)
  then deny ()
;;

let authorize_recipient t ~method_ ~params =
  match method_ with
  | "inbox.read" | "inbox.wait" | "inbox.ack" | "request.accept" | "request.acknowledge"
    ->
    let recipient = Json.field params "recipient" in
    (match Api_codec.decode Communication_recipient.codec recipient |> Disk.unwrap with
     | Actor actor when Id.Actor.equal t.actor actor -> ()
     | Actor _ | Run _ -> deny ())
  | _ -> ()
;;

let authorize t request =
  Json.decode (fun () ->
    let method_ = Protocol.Request.method_ request in
    let params = Protocol.Request.params request in
    authorize_method t method_;
    if
      (not (String.equal method_ "initialize"))
      && not
           (Id.Workspace.equal
              t.workspace
              (Id.Workspace.t_of_jsonaf (Json.field params "workspace_id")))
    then deny ();
    let check_actor actor =
      if not (Id.Actor.equal t.actor (Id.Actor.t_of_jsonaf actor)) then deny ()
    in
    (match Protocol.Request.mode request with
     | Write -> check_actor (Json.field params "actor_id")
     | Read -> Option.iter (Json.optional params "actor_id") ~f:check_actor);
    (match Api_catalog.validate_request ~method_ ~params with
     | Some valid -> Disk.unwrap valid
     | None -> deny ());
    authorize_recipient t ~method_ ~params;
    match method_ with
    | "transaction.apply" | "transaction.preflight" ->
      List.iter
        (Json.list (Json.field params "operations"))
        ~f:(fun operation ->
          let method_ = Json.text (Json.field operation "method") in
          authorize_method t method_;
          let params = Json.field operation "params" in
          if
            List.exists
              [ "workspace_id"; "actor_id"; "mutation_id"; "run_id" ]
              ~f:(fun key -> Option.is_some (Json.optional params key))
          then deny ();
          authorize_recipient t ~method_ ~params)
    | _ -> ())
;;

let socket t = t.socket
let authority t = t.authority
