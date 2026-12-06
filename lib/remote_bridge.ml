open Core

let run ~env ~profile =
  Disk.protect (fun () ->
    let profile = Remote_profile.load ~fs:(Eio.Stdenv.fs env) profile in
    if
      not
        (Option.value_map
           (Sys.getenv "SSH_ORIGINAL_COMMAND")
           ~default:false
           ~f:
             (String.equal
                (Ssh_endpoint.Authority.command (Remote_profile.authority profile))))
    then Json.fail Blocked "SSH command does not match the Workgraph authority";
    let clock = Eio.Stdenv.mono_clock env in
    let timeout_seconds = 3600. in
    let client =
      Client.connect ~env (Unix_socket (Remote_profile.socket profile)) ~timeout_seconds
      |> Disk.unwrap
    in
    let stdin = Eio.Stdenv.stdin env in
    let stdout = Eio.Stdenv.stdout env in
    Framing.write
      stdout
      (Ssh_endpoint.Authority.greeting (Remote_profile.authority profile));
    let response =
      let input =
        try
          Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds clock 30.) (fun () ->
            Some (Json.decode (fun () -> Framing.read stdin)))
        with
        | End_of_file | Eio.Time.Timeout -> None
      in
      Option.map input ~f:(fun input ->
        let invalid id error =
          Protocol.error_response_json ~id ~code:Invalid_envelope error
        in
        match input with
        | Error error -> invalid `Null error
        | Ok value ->
          (match Protocol.Request.of_json value with
           | Error error ->
             invalid
               (Option.value (Protocol.server_request_id value) ~default:`Null)
               error
           | Ok request ->
             let reply =
               let open Result.Let_syntax in
               let%bind () = Remote_profile.authorize profile request in
               Client.execute client request
             in
             Protocol.response_json
               request
               (match reply with
                | Ok response -> response
                | Error problem -> Failure problem)))
    in
    Option.iter response ~f:(Framing.write stdout))
;;
