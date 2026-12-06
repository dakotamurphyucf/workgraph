open Core

let max_header_bytes = 32 * 1024
let max_connections = Service_admission.connection_limit
let max_inflight_body_bytes = 32 * 1024 * 1024
let header_seconds = 15.
let body_seconds = 20.
let write_seconds = 15.
let daemon_seconds = 3600.

type status =
  | Success
  | No_content
  | Bad_request
  | Unauthorized
  | Not_found
  | Method_not_allowed of { allow : string }
  | Request_timeout
  | Length_required
  | Content_too_large
  | Unsupported_media_type
  | Expectation_failed
  | Headers_too_large
  | Service_unavailable

exception Http_error of status * string
exception Peer_closed

let status_line = function
  | Success -> "200 OK"
  | No_content -> "204 No Content"
  | Bad_request -> "400 Bad Request"
  | Unauthorized -> "401 Unauthorized"
  | Not_found -> "404 Not Found"
  | Method_not_allowed _ -> "405 Method Not Allowed"
  | Request_timeout -> "408 Request Timeout"
  | Length_required -> "411 Length Required"
  | Content_too_large -> "413 Content Too Large"
  | Unsupported_media_type -> "415 Unsupported Media Type"
  | Expectation_failed -> "417 Expectation Failed"
  | Headers_too_large -> "431 Request Header Fields Too Large"
  | Service_unavailable -> "503 Service Unavailable"
;;

let reject status message = raise (Http_error (status, message))
let bad_request message = reject Bad_request message

let method_not_allowed ~allow =
  reject
    (Method_not_allowed { allow })
    "method is unavailable for this Workgraph endpoint"
;;

type head =
  { method_ : string
  ; target : string
  ; http_1_1 : bool
  ; keep_alive : bool
  ; authorization : string option
  ; content_type : string option
  ; content_length : string option
  ; expect_continue : bool
  }

let is_token_char = function
  | 'A' .. 'Z'
  | 'a' .. 'z'
  | '0' .. '9'
  | '!'
  | '#'
  | '$'
  | '%'
  | '&'
  | '\''
  | '*'
  | '+'
  | '-'
  | '.'
  | '^'
  | '_'
  | '`'
  | '|'
  | '~' -> true
  | _ -> false
;;

let is_token value =
  (not (String.is_empty value)) && String.for_all value ~f:is_token_char
;;

let is_whitespace = function
  | ' ' | '\t' -> true
  | _ -> false
;;

let read_head input =
  let origin = Eio.Buf_read.consumed_bytes input in
  let read_line () =
    let line =
      Eio.Buf_read.take_while
        (function
          | '\r' | '\n' -> false
          | _ -> true)
        input
    in
    if
      not
        (Char.equal (Eio.Buf_read.any_char input) '\r'
         && Char.equal (Eio.Buf_read.any_char input) '\n')
    then bad_request "HTTP headers require CRLF line endings";
    if Eio.Buf_read.consumed_bytes input - origin > max_header_bytes
    then reject Headers_too_large "HTTP headers exceed the size limit";
    line
  in
  let method_, target, http_1_1 =
    match String.split (read_line ()) ~on:' ' with
    | [ method_; target; version ]
      when is_token method_
           && String.is_prefix target ~prefix:"/"
           && String.for_all target ~f:(fun c -> Char.(c > ' ' && c < '\127')) ->
      (match version with
       | "HTTP/1.1" -> method_, target, true
       | "HTTP/1.0" -> method_, target, false
       | _ -> bad_request "HTTP version must be 1.0 or 1.1")
    | _ -> bad_request "invalid HTTP request line"
  in
  let rec read_headers headers =
    match read_line () with
    | "" -> List.rev headers
    | line ->
      (match String.lsplit2 line ~on:':' with
       | Some (name, value)
         when is_token name
              && String.for_all value ~f:(fun c ->
                Char.equal c '\t' || Char.(c >= ' ' && c <> '\127')) ->
         let name = String.lowercase name in
         let value = String.strip value ~drop:is_whitespace in
         read_headers ((name, value) :: headers)
       | _ -> bad_request "invalid HTTP header")
  in
  let headers = read_headers [] in
  let values name =
    List.filter_map headers ~f:(fun (key, value) ->
      Option.some_if (String.equal key name) value)
  in
  let single name =
    match values name with
    | [] -> None
    | [ value ] -> Some value
    | _ -> bad_request ("multiple HTTP " ^ name ^ " headers")
  in
  (match single "host" with
   | Some host
     when (not (String.is_empty host))
          && String.for_all host ~f:(fun c -> not (is_whitespace c || Char.equal c ','))
     -> ()
   | None when not http_1_1 -> ()
   | _ -> bad_request "a valid HTTP Host header is required");
  if not (List.is_empty (values "transfer-encoding"))
  then bad_request "HTTP Transfer-Encoding is unsupported";
  let connection_options =
    List.concat_map (values "connection") ~f:(fun value ->
      String.split value ~on:','
      |> List.map ~f:(fun value ->
        String.strip value ~drop:is_whitespace |> String.lowercase))
  in
  if not (List.for_all connection_options ~f:is_token)
  then bad_request "invalid HTTP Connection header";
  let keep_alive =
    (not (List.mem connection_options "close" ~equal:String.equal))
    && (http_1_1 || List.mem connection_options "keep-alive" ~equal:String.equal)
  in
  let authorization = single "authorization" in
  let content_length = single "content-length" in
  let expect_continue =
    match single "expect" with
    | None -> false
    | Some expect when http_1_1 && String.Caseless.equal expect "100-continue" -> true
    | Some _ -> reject Expectation_failed "unsupported HTTP expectation"
  in
  { method_
  ; target
  ; http_1_1
  ; keep_alive
  ; authorization
  ; content_type = single "content-type"
  ; content_length
  ; expect_continue
  }
;;

let read_content_length value =
  if
    String.is_empty value
    || not
         (String.for_all value ~f:(function
            | '0' .. '9' -> true
            | _ -> false))
  then bad_request "HTTP Content-Length must be an unsigned decimal";
  String.fold value ~init:0 ~f:(fun length digit ->
    let next = (length * 10) + Char.to_int digit - Char.to_int '0' in
    if next > Framing.max_bytes
    then reject Content_too_large "HTTP body exceeds the Workgraph frame limit";
    next)
;;

let authenticate config authorization =
  let token =
    Option.bind authorization ~f:(fun authorization ->
      match String.lsplit2 authorization ~on:' ' with
      | Some (scheme, token)
        when String.Caseless.equal scheme "bearer"
             && (not (String.is_empty token))
             && String.for_all token ~f:(fun c ->
               Char.(c > ' ' && c < '\127' && c <> ',')) -> Some token
      | _ -> None)
  in
  match Option.bind token ~f:(Remote_http_config.authenticate config) with
  | Some credential -> credential
  | None -> reject Unauthorized "valid Workgraph bearer credential required"
;;

let send ~clock flow ~keep_alive ?(headers = []) status body =
  let header_lines =
    List.map headers ~f:(fun (name, value) -> name ^ ": " ^ value ^ "\r\n")
  in
  let body_headers =
    Option.value_map body ~default:"" ~f:(fun body ->
      sprintf
        "Content-Type: application/json; charset=utf-8\r\nContent-Length: %d\r\n"
        (String.length body))
  in
  let head =
    String.concat
      ([ "HTTP/1.1 " ^ status_line status ^ "\r\n"
       ; (if keep_alive then "Connection: keep-alive\r\n" else "Connection: close\r\n")
       ; "Cache-Control: no-store\r\n"
       ; "X-Content-Type-Options: nosniff\r\n"
       ; body_headers
       ]
       @ header_lines
       @ [ "\r\n" ])
  in
  let buffers =
    Cstruct.of_string head :: Option.to_list (Option.map body ~f:Cstruct.of_string)
  in
  Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds clock write_seconds) (fun () ->
    Eio.Flow.write flow buffers)
;;

let send_error ~clock flow status message =
  let headers =
    match status with
    | Unauthorized -> [ "WWW-Authenticate", "Bearer" ]
    | Method_not_allowed { allow } -> [ "Allow", allow ]
    | _ -> []
  in
  let body = Json.canonical (Json.obj [ "error", Json.string message ]) in
  send ~clock flow ~keep_alive:false ~headers status (Some body)
;;

let application_failure ~id kind message =
  Protocol.error_response_json ~id ~code:Application_failure (Problem.create kind message)
;;

let forward ~net ~clock ~socket ~reserve_response ~id ~mode request =
  let attempted = ref false in
  let failure () =
    if !attempted && Protocol.Request.equal_mode mode Write
    then
      application_failure
        ~id
        Outcome_unknown
        "Workgraph daemon response was lost; retry the identical saved request or \
         inspect its receipt"
    else application_failure ~id Storage_unavailable "Workgraph daemon exchange failed"
  in
  try
    Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds clock daemon_seconds) (fun () ->
      Eio.Switch.run (fun sw ->
        let flow = Eio.Net.connect ~sw net (`Unix socket) in
        if not (Platform.socket_connected flow)
        then Json.fail Storage_unavailable "cannot connect to Workgraph daemon";
        attempted := true;
        Framing.write flow request;
        Framing.read_with_reservation flow ~reserve:reserve_response))
  with
  | Eio.Io _ | Eio.Time.Timeout | End_of_file | Json.Decode_error _ -> failure ()
;;

let dispatch ~net ~clock ~socket ~reserve_response ~watch_peer credential body =
  let invalid ~id error = Protocol.error_response_json ~id ~code:Invalid_envelope error in
  match Json.parse body with
  | Error error -> Some (invalid ~id:`Null error)
  | Ok envelope ->
    let id = Option.value (Protocol.server_request_id envelope) ~default:`Null in
    let authorize () =
      let open Result.Let_syntax in
      let%bind () = Protocol.validate_server_request envelope in
      let client_id =
        match id with
        | `String value -> value
        | _ -> "0"
      in
      let method_ = Json.text (Json.field envelope "method") in
      let params =
        Option.value (Json.optional envelope "params") ~default:(Json.obj [])
      in
      Protocol.Request.create ~id:client_id ~method_ ~params
    in
    (match envelope with
     | `Object fields when not (List.Assoc.mem fields "id" ~equal:String.equal) -> None
     | _ ->
       (match authorize () with
        | Error error -> Some (invalid ~id error)
        | Ok request ->
          (match Remote_http_config.authorize credential request with
           | Error error ->
             Some (Protocol.error_response_json ~id ~code:Application_failure error)
           | Ok () ->
             let mode = Protocol.Request.mode request in
             let exchange () =
               forward ~net ~clock ~socket ~reserve_response ~id ~mode envelope
             in
             let reply =
               match Protocol.Request.method_ request with
               | "changes.wait" | "inbox.wait" | "attention.wait" -> watch_peer exchange
               | _ -> exchange ()
             in
             Some reply)))
;;

let with_body_reservation inflight_bytes ~bytes ~f =
  if !inflight_bytes + bytes > max_inflight_body_bytes
  then reject Service_unavailable "Workgraph request body capacity is full";
  inflight_bytes := !inflight_bytes + bytes;
  Exn.protect ~f ~finally:(fun () -> inflight_bytes := !inflight_bytes - bytes)
;;

let serve ~sw ~net ~clock ~config ~inflight_bytes ~responses flow =
  let input = Eio.Buf_read.of_flow ~max_size:max_header_bytes flow in
  let pending_input = ref None in
  let watch_peer exchange =
    let readable, resolve = Eio.Promise.create () in
    (* The peek remains in progress if the upstream reply wins. Cancelling a
       TLS read mid-record would invalidate the connection. The next turn
       awaits this reader before it touches the shared input buffer. *)
    pending_input := Some readable;
    Eio.Fiber.fork_daemon ~sw (fun () ->
      let ready =
        match Eio.Buf_read.peek_char input with
        | Some _ -> true
        | None -> false
        | exception (Tls_eio.Tls_alert _ | Tls_eio.Tls_failure _ | Eio.Io _ | End_of_file)
          -> false
      in
      Eio.Promise.resolve resolve ready;
      `Stop_daemon);
    Eio.Fiber.first exchange (fun () ->
      if Eio.Promise.await readable then Eio.Fiber.await_cancel () else raise Peer_closed)
  in
  let rpc_path = "/rpc/" ^ Remote_http_config.authority config in
  let socket = Remote_http_config.socket config in
  let response_for_request head =
    if String.equal head.target "/healthz"
    then (
      if not (String.equal head.method_ "GET") then method_not_allowed ~allow:"GET";
      let bytes =
        Option.value_map head.content_length ~default:0 ~f:read_content_length
      in
      if bytes <> 0 || head.expect_continue then bad_request "health request has a body";
      send ~clock flow ~keep_alive:head.keep_alive Success (Some "{}"))
    else (
      if not (String.equal head.target rpc_path)
      then reject Not_found "unknown Workgraph endpoint";
      if not (String.equal head.method_ "POST") then method_not_allowed ~allow:"POST";
      let credential = authenticate config head.authorization in
      let bytes =
        match head.content_length with
        | Some length -> read_content_length length
        | None -> reject Length_required "RPC request requires Content-Length"
      in
      let json_media_type value =
        let media_type =
          String.lsplit2 value ~on:';' |> Option.value_map ~default:value ~f:fst
        in
        String.Caseless.equal (String.strip media_type) "application/json"
      in
      if not (Option.exists head.content_type ~f:json_media_type)
      then
        reject Unsupported_media_type "RPC requests require Content-Type application/json";
      with_body_reservation inflight_bytes ~bytes ~f:(fun () ->
        if head.expect_continue && bytes > 0
        then
          Eio.Time.Timeout.run_exn
            (Eio.Time.Timeout.seconds clock write_seconds)
            (fun () -> Eio.Flow.copy_string "HTTP/1.1 100 Continue\r\n\r\n" flow);
        let body =
          try
            Eio.Time.Timeout.run_exn
              (Eio.Time.Timeout.seconds clock body_seconds)
              (fun () ->
                 let body = Cstruct.create bytes in
                 Eio.Flow.read_exact (Eio.Buf_read.as_flow input) body;
                 Cstruct.to_string body)
          with
          | Eio.Time.Timeout ->
            reject Request_timeout "HTTP request body deadline exceeded"
          | End_of_file -> bad_request "incomplete HTTP request body"
        in
        (* A separate response budget lets a stream waiting for a response
           allocation hold its request reservation without blocking other replies. *)
        let response_bytes = ref 0 in
        let reserve_response ~bytes =
          Service_admission.reserve_frame responses ~bytes;
          response_bytes := bytes
        in
        Exn.protect
          ~finally:(fun () ->
            if !response_bytes > 0
            then Service_admission.release_frame responses ~bytes:!response_bytes)
          ~f:(fun () ->
            (* HTTP/1.0 callers can finish a request with a TCP half-close
               while they still expect the response. Observe early EOF on
               HTTP/1.1 RPC waits. Mutation exchanges always run independently. *)
            let watch_peer =
              if head.http_1_1 then watch_peer else fun exchange -> exchange ()
            in
            match
              dispatch ~net ~clock ~socket ~reserve_response ~watch_peer credential body
            with
            | None -> send ~clock flow ~keep_alive:head.keep_alive No_content None
            | Some response ->
              send
                ~clock
                flow
                ~keep_alive:head.keep_alive
                Success
                (Some (Json.canonical response)))))
  in
  let rec loop () =
    let head =
      Eio.Time.Timeout.run_exn (Eio.Time.Timeout.seconds clock header_seconds) (fun () ->
        Option.iter !pending_input ~f:(fun readable ->
          if not (Eio.Promise.await readable) then raise Peer_closed;
          pending_input := None);
        read_head input)
    in
    response_for_request head;
    if head.keep_alive then loop ()
  in
  try loop () with
  | Peer_closed -> ()
  | Http_error (status, message) -> send_error ~clock flow status message
  | Eio.Buf_read.Buffer_limit_exceeded ->
    send_error ~clock flow Headers_too_large "HTTP headers exceed the size limit"
;;

module Serialized_writes = struct
  type transport = [ Eio.Flow.two_way_ty | Eio.Resource.close_ty ] Eio.Resource.t

  module Flow = struct
    type t =
      { flow : transport
      ; writes : Eio.Mutex.t
      }

    let read_methods = []
    let single_read t buffer = Eio.Flow.single_read t.flow buffer
    let shutdown t command = Eio.Flow.shutdown t.flow command
    let close t = Eio.Resource.close t.flow

    let write t f =
      try Eio.Mutex.use_rw ~protect:false t.writes f with
      | Eio.Mutex.Poisoned exn -> raise exn
    ;;

    let single_write t buffers =
      write t (fun () ->
        Eio.Flow.write t.flow buffers;
        Cstruct.lenv buffers)
    ;;

    let copy t ~src = write t (fun () -> Eio.Flow.copy src t.flow)
  end

  let handler =
    Eio.Resource.handler
      [ H (Eio.Flow.Pi.Source, (module Flow))
      ; H (Eio.Flow.Pi.Sink, (module Flow))
      ; H (Eio.Flow.Pi.Shutdown, (module Flow))
      ; H (Eio.Resource.Close, Flow.close)
      ]
  ;;

  let wrap flow =
    let wrapped : Flow.t = { flow :> transport; writes = Eio.Mutex.create () } in
    Eio.Resource.T (wrapped, handler)
  ;;
end

let load_tls ~fs (certificate, key) =
  Http_endpoint.initialize_tls_rng ();
  let read path operation =
    Local_file.read ~operation ~max_bytes:65536 Eio.Path.(fs / path)
  in
  let certificate =
    match
      X509.Certificate.decode_pem_multiple
        (read certificate "read remote TLS certificate")
    with
    | Ok (_ :: _ as chain) -> chain
    | Ok [] | Error _ -> Json.fail Invalid_argument "invalid remote TLS certificate chain"
  in
  let key =
    match X509.Private_key.decode_pem (read key "read remote TLS private key") with
    | Ok key -> key
    | Error _ -> Json.fail Invalid_argument "invalid remote TLS private key"
  in
  match
    Tls.Config.server
      ~version:(`TLS_1_2, `TLS_1_3)
      ~reneg:false
      ~certificates:(`Single (certificate, key))
      ~alpn_protocols:[ "http/1.1" ]
      ()
  with
  | Ok tls -> tls
  | Error (`Msg _) ->
    Json.fail
      Invalid_argument
      "invalid remote TLS certificate and private key configuration"
;;

let run ~env ~config =
  Disk.protect (fun () ->
    let fs = Eio.Stdenv.fs env in
    let net = Eio.Stdenv.net env in
    let clock = Eio.Stdenv.mono_clock env in
    let config = Remote_http_config.load ~fs config in
    let ip =
      match Ipaddr.of_string (Remote_http_config.bind config) with
      | Ok ip -> Ipaddr.to_octets ip |> Eio.Net.Ipaddr.of_raw
      | Error _ -> Json.fail Invalid_argument "remote bind address must be numeric"
    in
    let tls = Option.map (Remote_http_config.tls config) ~f:(load_tls ~fs) in
    (* All connections run as fibers on this domain and own their input readers. *)
    let inflight_bytes = ref 0 in
    let responses = Service_admission.create () in
    Eio.Switch.run (fun sw ->
      let listener =
        Eio.Net.listen
          ~sw
          ~reuse_addr:true
          ~backlog:max_connections
          net
          (`Tcp (ip, Remote_http_config.port config))
      in
      let handle flow =
        Eio.Switch.run (fun sw ->
          serve ~sw ~net ~clock ~config ~inflight_bytes ~responses flow;
          Eio.Time.Timeout.run_exn
            (Eio.Time.Timeout.seconds clock write_seconds)
            (fun () -> Eio.Flow.shutdown flow `Send))
      in
      Eio.Net.run_server ~max_connections ~on_error:raise listener (fun flow _peer ->
        try
          match tls with
          | None -> handle flow
          | Some tls ->
            (* Concurrent reads may emit TLS control records. The pinned TLS
               engine updates its state before yielding to this raw writer;
               serialize complete writes to preserve record order on the stream. *)
            let flow = Serialized_writes.wrap flow in
            let flow =
              Eio.Time.Timeout.run_exn
                (Eio.Time.Timeout.seconds clock header_seconds)
                (fun () -> Tls_eio.server_of_flow tls flow)
            in
            handle flow
        with
        | Tls_eio.Tls_alert _
        | Tls_eio.Tls_failure _
        | Eio.Io _
        | End_of_file
        | Eio.Time.Timeout -> ())))
;;
