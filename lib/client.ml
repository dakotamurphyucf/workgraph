open Core

type t = { execute : Protocol.Request.t -> (Protocol.response, Problem.t) Result.t }

type endpoint =
  | Unix_socket of string
  | Ssh of Ssh_endpoint.t
  | Https of Http_endpoint.t

let create_exchange ~clock ~timeout_seconds ~connection_failure ~exchange =
  Json.decode (fun () ->
    if
      (not (Float.is_finite timeout_seconds))
      || Float.(timeout_seconds <= 0. || timeout_seconds > 3600.)
    then Json.fail Invalid_argument "timeout requires 0..3600 seconds (exclusive zero)";
    let execute request =
      let attempted = ref false in
      let failure message =
        let uncertain =
          !attempted && Protocol.Request.equal_mode (Protocol.Request.mode request) Write
        in
        Error
          (Problem.create
             (if uncertain then Outcome_unknown else Storage_unavailable)
             (if uncertain
              then message ^ "; retry the identical saved request or inspect its receipt"
              else message))
      in
      try
        match
          Disk.protect (fun () ->
            Eio.Time.Timeout.run_exn
              (Eio.Time.Timeout.seconds clock timeout_seconds)
              (fun () ->
                 Eio.Switch.run (fun sw ->
                   exchange
                     ~sw
                     request
                     ~on_attempt:(fun () -> attempted := true)
                     ~decode:(fun response ->
                       Protocol.decode_response request response |> Disk.unwrap))))
        with
        | Ok response -> Ok response
        | Error error
          when Problem.equal_kind error.kind Unsupported_version
               && String.equal (Protocol.Request.method_ request) "initialize" ->
          Error error
        | Error error ->
          failure (if !attempted then error.message else connection_failure)
      with
      | Eio.Time.Timeout -> failure "request timed out"
      | End_of_file ->
        failure
          (if !attempted then "connection ended before response" else connection_failure)
    in
    { execute })
;;

let create_local ~net ~clock ~socket ~timeout_seconds ~recognized_socket =
  Result.bind (Platform.validate_socket_path socket) ~f:(fun () ->
    create_exchange
      ~clock
      ~timeout_seconds
      ~connection_failure:
        (sprintf
           "cannot connect to Workgraph socket %S; start the daemon or check the socket \
            path and permissions"
           socket)
      ~exchange:(fun ~sw:_ request ~on_attempt ~decode ->
        let recognized = lazy (recognized_socket ()) in
        let rec attempt remaining delay =
          let result =
            Eio.Switch.run (fun sw ->
              let connect () =
                match Eio.Net.connect ~sw net (`Unix socket) with
                | flow -> if Platform.socket_connected flow then Some flow else None
                | exception
                    (Eio.Io (Eio.Net.E (Connection_failure (Refused _)), _) as exn) ->
                  if remaining > 0 && Lazy.force recognized then None else raise exn
                | exception
                    Eio.Io
                      (Eio.Exn.X (Eio_unix.Unix_error ((EAGAIN | EWOULDBLOCK), _, _)), _)
                  -> None
              in
              Option.map (connect ()) ~f:(fun flow ->
                on_attempt ();
                Framing.write flow (Protocol.Request.to_json request);
                decode (Framing.read flow)))
          in
          match result with
          | Some response -> response
          | None when remaining > 0 ->
            let now = Eio.Time.Mono.now clock |> Mtime.to_uint64_ns in
            let spread = Int64.(to_int_exn (bit_and now 255L)) in
            let jitter = 0.75 +. (Float.of_int spread /. 510.) in
            Eio.Time.Mono.sleep clock (delay *. jitter);
            attempt (remaining - 1) (Float.min 0.8 (delay *. 2.))
          | None -> Json.fail Storage_unavailable "Unix socket connect backlog is full"
        in
        attempt 20 0.025))
;;

let create ~net ~clock ~socket ~timeout_seconds =
  create_local ~net ~clock ~socket ~timeout_seconds ~recognized_socket:(fun () -> false)
;;

let connect ?sw ~env endpoint ~timeout_seconds =
  let clock = Eio.Stdenv.mono_clock env in
  match endpoint with
  | Unix_socket socket ->
    create_local
      ~net:(Eio.Stdenv.net env)
      ~clock
      ~socket
      ~timeout_seconds
      ~recognized_socket:(fun () ->
        Platform.Socket_owner.recognizes ~fs:(Eio.Stdenv.fs env) ~path:socket)
  | Ssh endpoint ->
    create_exchange
      ~clock
      ~timeout_seconds
      ~connection_failure:
        (sprintf
           "cannot verify Workgraph SSH endpoint %S; check SSH authentication, host key \
            and server authority"
           (Ssh_endpoint.to_string endpoint))
      ~exchange:(fun ~sw request ~on_attempt ~decode ->
        let manager = Eio.Stdenv.process_mgr env in
        let child_input, write_request = Eio.Process.pipe ~sw manager in
        let read_response, child_output = Eio.Process.pipe ~sw manager in
        let _ssh =
          Eio.Process.spawn
            ~sw
            manager
            ~stdin:child_input
            ~stdout:child_output
            ~stderr:(Eio.Stdenv.stderr env)
            (Ssh_endpoint.arguments endpoint)
        in
        Eio.Resource.close child_input;
        Eio.Resource.close child_output;
        let greeting = Framing.read read_response in
        if
          not
            (String.equal
               (Json.canonical greeting)
               (Json.canonical (Ssh_endpoint.greeting endpoint)))
        then Json.fail Invalid_argument "unexpected SSH authority greeting";
        on_attempt ();
        Framing.write write_request (Protocol.Request.to_json request);
        Eio.Resource.close write_request;
        decode (Framing.read read_response))
  | Https endpoint ->
    Result.bind (Http_endpoint.prepare endpoint ?sw ~env ()) ~f:(fun connection ->
      create_exchange
        ~clock
        ~timeout_seconds
        ~connection_failure:
          (sprintf
             "cannot verify Workgraph HTTPS endpoint %S; check reachability and TLS trust"
             (Http_endpoint.to_string endpoint))
        ~exchange:(fun ~sw request ~on_attempt ~decode ->
          Http_endpoint.exchange
            connection
            ~sw
            (Protocol.Request.to_json request)
            ~on_attempt
            ~decode))
;;

let execute t request = t.execute request
let invoke t request = Result.bind (execute t request) ~f:Protocol.result

module Commit = Mutation_acknowledgement.Commit

let mutate t ?run ~workspace ~actor ~mutation_id command =
  Json.decode (fun () ->
    let method_, params = Wire_command.encode command |> Disk.unwrap in
    let params =
      Mutation_request.params
        { workspace; actor; mutation = mutation_id; run }
        ~parameters:params
      |> Disk.unwrap
    in
    let request =
      Protocol.Request.create ~id:"client-mutation" ~method_ ~params |> Disk.unwrap
    in
    let response = invoke t request |> Disk.unwrap in
    let decoded = Json.decode (fun () -> Api_response.of_json response |> Disk.unwrap) in
    match decoded with
    | Ok response -> Mutation_acknowledgement.of_response response ~method_ |> Disk.unwrap
    | Error error ->
      Json.fail Outcome_unknown ("invalid mutation acknowledgement: " ^ error.message))
;;

module Administration = struct
  type t =
    | Create of
        { workspace : Id.Workspace.t
        ; name : string
        ; root : string
        }
    | Register of { root : string }
    | Open of Id.Workspace.t
    | Close of Id.Workspace.t
    | Unregister of Id.Workspace.t
    | Export of
        { workspace : Id.Workspace.t
        ; destination : string
        }
    | Export_all of
        { destination : string
        ; allow_partial : bool
        }
    | Cancel_export of { job_id : string }
    | Retry_export of { job_id : string }
    | Restore of
        { directory : string
        ; root : string
        }
    | Restore_all of
        { directory : string
        ; roots : (Id.Workspace.t * string) list
        }
    | Cancel_restore of
        { target_actor : Id.Actor.t
        ; target_mutation : Id.Mutation.t
        }
end

let administrate t ~actor ~mutation_id command =
  Json.decode (fun () ->
    let method_, fields =
      match command with
      | Administration.Create { workspace; name; root } ->
        ( "workspace.create"
        , [ "workspace_id", Id.Workspace.jsonaf_of_t workspace
          ; "name", Json.string name
          ; "root", Json.string root
          ] )
      | Register { root } -> "workspace.register", [ "root", Json.string root ]
      | Open id -> "workspace.open", [ "workspace_id", Id.Workspace.jsonaf_of_t id ]
      | Close id -> "workspace.close", [ "workspace_id", Id.Workspace.jsonaf_of_t id ]
      | Unregister id ->
        "workspace.unregister", [ "workspace_id", Id.Workspace.jsonaf_of_t id ]
      | Export { workspace; destination } ->
        ( "workspace.export"
        , [ "workspace_id", Id.Workspace.jsonaf_of_t workspace
          ; "destination", Json.string destination
          ] )
      | Export_all { destination; allow_partial } ->
        ( "daemon.export_all"
        , [ "destination", Json.string destination
          ; ("allow_partial", if allow_partial then `True else `False)
          ] )
      | Cancel_export { job_id } -> "export.cancel", [ "job_id", Json.string job_id ]
      | Retry_export { job_id } -> "export.retry", [ "job_id", Json.string job_id ]
      | Restore { directory; root } ->
        ( "workspace.restore"
        , [ "directory", Json.string directory; "root", Json.string root ] )
      | Restore_all { directory; roots } ->
        ( "daemon.restore_all"
        , [ "directory", Json.string directory
          ; ( "roots"
            , Json.obj
                (List.map roots ~f:(fun (id, root) ->
                   Id.Workspace.to_string id, Json.string root)) )
          ] )
      | Cancel_restore { target_actor; target_mutation } ->
        ( "restore.cancel"
        , [ "target_actor_id", Id.Actor.jsonaf_of_t target_actor
          ; "target_mutation_id", Id.Mutation.jsonaf_of_t target_mutation
          ] )
    in
    let params =
      Json.obj
        ([ "actor_id", Id.Actor.jsonaf_of_t actor
         ; "mutation_id", Id.Mutation.jsonaf_of_t mutation_id
         ]
         @ fields)
    in
    let response =
      Protocol.Request.create ~id:"client-admin" ~method_ ~params
      |> Disk.unwrap
      |> invoke t
      |> Disk.unwrap
    in
    let decoded = Api_response.of_json response |> Disk.unwrap in
    Api_response.require_durable decoded |> Disk.unwrap;
    response)
;;

module Query_result = struct
  type t =
    { workspace_revision : Api_position.Workspace_revision.t
    ; data : Jsonaf.t
    ; budget : Jsonaf.t
    }
end

let query t ~workspace ~parameters selector =
  Json.decode (fun () ->
    let request = Query_request.encode selector ~workspace ~parameters |> Disk.unwrap in
    let response = invoke t request |> Disk.unwrap in
    let response = Api_response.of_json response |> Disk.unwrap in
    let meta = Api_response.meta response in
    { Query_result.workspace_revision =
        Api_codec.decode
          Api_position.Workspace_revision.codec
          (Json.field meta "workspace_revision")
        |> Disk.unwrap
    ; data = Api_response.data response
    ; budget = Json.field meta "budget"
    })
;;
