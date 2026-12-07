open Core

type peer =
  | Dns of [ `host ] Domain_name.t
  | Ip of Ipaddr.t

type t =
  { url : string
  ; host : string
  ; host_header : string
  ; port : int
  ; path : string
  ; peer : peer
  ; token_file : string option
  }

let invalid_url () =
  Json.fail Invalid_argument "URL requires https://HOST[:port]/rpc/AUTHORITY"
;;

let dns_or_ipv4 host =
  if
    String.is_empty host
    || String.length host > 254
    || not
         (String.for_all host ~f:(function
            | 'A' .. 'Z' | 'a' .. 'z' | '0' .. '9' | '-' | '.' -> true
            | _ -> false))
  then invalid_url ();
  match Ipaddr.V4.of_string host with
  | Ok ip -> Ip (V4 ip)
  | Error _ ->
    (match Result.bind (Domain_name.of_string host) ~f:Domain_name.host with
     | Ok dns -> Dns dns
     | Error _ -> invalid_url ())
;;

let parse_port = function
  | "" -> 443
  | value ->
    (match String.chop_prefix value ~prefix:":" with
     | Some port
       when String.length port > 0
            && String.length port <= 5
            && String.for_all port ~f:Char.is_digit ->
       let port = Int.of_string port in
       if port < 1 || port > 65535 then invalid_url ();
       port
     | _ -> invalid_url ())
;;

let parse_host host_header =
  if String.is_prefix host_header ~prefix:"["
  then (
    match String.lsplit2 host_header ~on:']' with
    | None -> invalid_url ()
    | Some (literal, port) ->
      let host = String.drop_prefix literal 1 in
      (match Ipaddr.V6.of_string host with
       | Ok ip -> host, Ip (V6 ip), parse_port port
       | Error _ -> invalid_url ()))
  else (
    let host, port =
      match String.lsplit2 host_header ~on:':' with
      | None -> host_header, 443
      | Some (host, port) -> host, parse_port (":" ^ port)
    in
    host, dns_or_ipv4 host, port)
;;

let of_string ?token_file url =
  Json.decode (fun () ->
    Option.iter token_file ~f:Disk.absolute;
    let address =
      match String.chop_prefix url ~prefix:"https://" with
      | Some address -> address
      | None -> invalid_url ()
    in
    let host_header, authority =
      match String.lsplit2 address ~on:'/' with
      | Some (host_header, path) ->
        (match String.chop_prefix path ~prefix:"rpc/" with
         | Some authority -> host_header, authority
         | None -> invalid_url ())
      | None -> invalid_url ()
    in
    let authority = Remote_authority.of_string authority |> Disk.unwrap in
    let host, peer, port = parse_host host_header in
    { url
    ; host
    ; host_header
    ; port
    ; path = "/rpc/" ^ Remote_authority.to_string authority
    ; peer
    ; token_file
    })
;;

let to_string t = t.url
let token_file t = t.token_file

type channel =
  { tls_flow : Tls_eio.t
  ; input : Eio.Buf_read.t
  }

type scope =
  { sw : Eio.Switch.t
  ; access : Eio.Semaphore.t
  ; mutable idle : (channel * Mtime.t) option
  }

type connection =
  { endpoint : t
  ; net : [ `Unix | `Generic ] Eio.Net.ty Eio.Resource.t
  ; clock : Eio.Time.Mono.ty Eio.Resource.t
  ; token : string
  ; tls : Tls.Config.client
  ; scope : scope option
  }

let rng_lock = Stdlib.Mutex.create ()

let initialize_tls_rng () =
  Stdlib.Mutex.protect rng_lock (fun () ->
    match Mirage_crypto_rng.default_generator () with
    | _ -> ()
    | exception Mirage_crypto_rng.No_default_generator ->
      Mirage_crypto_rng_unix.use_default ())
;;

let load_token t ~fs =
  let path =
    match t.token_file, Sys.getenv "WORKGRAPH_TOKEN_FILE" with
    | Some path, _ | None, Some path -> path
    | None, None ->
      Json.fail
        Invalid_argument
        "HTTPS requires WORKGRAPH_TOKEN_FILE or context token_file"
  in
  let operation = "read HTTPS token file" in
  Local_file.protect ~operation ~path (fun () ->
    Disk.absolute path;
    let file = Eio.Path.(fs / path) in
    let stat = Eio.Path.stat ~follow:false file in
    if stat.perm land 0o077 <> 0
    then Json.fail Invalid_argument "HTTPS token file must have private permissions";
    let bytes = Local_file.read ~max_bytes:258 ~operation file in
    let token =
      match String.chop_suffix bytes ~suffix:"\r\n" with
      | Some token -> token
      | None -> Option.value (String.chop_suffix bytes ~suffix:"\n") ~default:bytes
    in
    if not (Remote_http_config.valid_token token)
    then Json.fail Invalid_argument "HTTPS token file must contain one valid bearer token";
    token)
  |> Disk.unwrap
;;

let prepare endpoint ?sw ~env () =
  Json.decode (fun () ->
    let token = load_token endpoint ~fs:(Eio.Stdenv.fs env) in
    let authenticator =
      match
        Eio_unix.run_in_systhread ~label:"load TLS trust anchors" Ca_certs.authenticator
      with
      | Ok authenticator -> authenticator
      | Error (`Msg _) ->
        Json.fail
          Storage_unavailable
          "cannot load TLS trust anchors; check system trust or SSL_CERT_FILE"
    in
    let ip =
      match endpoint.peer with
      | Dns _ -> None
      | Ip ip -> Some ip
    in
    let tls =
      match
        Tls.Config.client
          ~version:(`TLS_1_2, `TLS_1_3)
          ~reneg:false
          ~authenticator
          ?ip
          ~alpn_protocols:[ "http/1.1" ]
          ()
      with
      | Ok tls -> tls
      | Error (`Msg _) -> Json.fail Storage_unavailable "cannot configure HTTPS client"
    in
    initialize_tls_rng ();
    let scope =
      Option.map sw ~f:(fun sw -> { sw; access = Eio.Semaphore.make 1; idle = None })
    in
    { endpoint
    ; net = Eio.Stdenv.net env
    ; clock = Eio.Stdenv.mono_clock env
    ; token
    ; tls
    ; scope
    })
;;

let max_header_bytes = 32 * 1024

let invalid_response message =
  Json.fail Storage_unavailable ("invalid HTTPS response: " ^ message)
;;

let require_crlf input =
  if not (String.equal (Eio.Buf_read.take 2 input) "\r\n")
  then invalid_response "expected CRLF"
;;

let read_line input =
  let line =
    Eio.Buf_read.take_while
      (function
        | '\r' | '\n' -> false
        | _ -> true)
      input
  in
  require_crlf input;
  line
;;

let header_name_char = function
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

let valid_header_text =
  String.for_all ~f:(fun ch -> Char.equal ch '\t' || Char.(ch >= ' ' && ch <> '\127'))
;;

let read_headers input ~check_limit =
  let rec loop headers =
    let line = read_line input in
    check_limit ();
    if String.is_empty line
    then headers
    else (
      match String.lsplit2 line ~on:':' with
      | Some (name, value)
        when (not (String.is_empty name))
             && String.for_all name ~f:header_name_char
             && valid_header_text value ->
        loop (Http.Header.add headers name (String.strip value))
      | _ -> invalid_response "malformed header")
  in
  loop (Http.Header.init ())
;;

let read_status input =
  match String.split (read_line input) ~on:' ' with
  | (("HTTP/1.0" | "HTTP/1.1") as version) :: status :: (_ :: _ as reason)
    when String.length status = 3
         && String.for_all status ~f:Char.is_digit
         && List.for_all reason ~f:valid_header_text -> version, Int.of_string status
  | _ -> invalid_response "malformed status line"
;;

let read_exact input length =
  let bytes = Cstruct.create length in
  Eio.Flow.read_exact (Eio.Buf_read.as_flow input) bytes;
  Cstruct.to_string bytes
;;

let read_chunked input =
  let start = Eio.Buf_read.consumed_bytes input in
  let body = Buffer.create 4096 in
  let check_overhead () =
    if Eio.Buf_read.consumed_bytes input - start - Buffer.length body > max_header_bytes
    then invalid_response "chunk framing exceeds byte limit"
  in
  let rec loop () =
    let line = read_line input in
    check_overhead ();
    let hex = List.hd_exn (String.split line ~on:';') in
    if String.is_empty hex || not (String.for_all hex ~f:Char.is_hex_digit)
    then invalid_response "malformed chunk size";
    match Int.of_string_opt ("0x" ^ hex) with
    | Some 0 ->
      ignore (read_headers input ~check_limit:check_overhead : Http.Header.t);
      Buffer.contents body
    | Some length when length > 0 && length <= Framing.max_bytes - Buffer.length body ->
      Buffer.add_string body (read_exact input length);
      require_crlf input;
      loop ()
    | Some _ | None -> invalid_response "body exceeds byte limit"
  in
  loop ()
;;

let read_response input =
  let start = Eio.Buf_read.consumed_bytes input in
  let check_limit () =
    if Eio.Buf_read.consumed_bytes input - start > max_header_bytes
    then invalid_response "headers exceed byte limit"
  in
  let rec read_final_headers () =
    let version, status = read_status input in
    let headers = read_headers input ~check_limit in
    if status >= 100 && status < 200 && status <> 101
    then read_final_headers ()
    else version, status, headers
  in
  let version, status, headers = read_final_headers () in
  if status <> 200
  then Json.fail Storage_unavailable (sprintf "Workgraph HTTPS returned HTTP %d" status);
  let json_content_type value =
    let media_type = List.hd_exn (String.split value ~on:';') |> String.strip in
    String.Caseless.equal media_type "application/json"
  in
  (match Http.Header.get_multi headers "content-type" with
   | [ value ] when json_content_type value -> ()
   | _ -> invalid_response "expected application/json");
  let body =
    match
      ( Http.Header.get_multi headers "transfer-encoding"
      , Http.Header.get_multi headers "content-length" )
    with
    | [ coding ], [] when String.Caseless.equal coding "chunked" -> read_chunked input
    | [], [ length ]
      when (not (String.is_empty length)) && String.for_all length ~f:Char.is_digit ->
      (match Int.of_string_opt length with
       | Some length when length > 0 && length <= Framing.max_bytes ->
         read_exact input length
       | Some _ | None -> invalid_response "body exceeds byte limit or is empty")
    | _ -> invalid_response "expected one supported body length or transfer encoding"
  in
  let connection_options =
    Http.Header.get_multi headers "connection"
    |> List.concat_map ~f:(fun value -> String.split value ~on:',')
    |> List.map ~f:String.strip
  in
  let has_option = List.mem connection_options ~equal:String.Caseless.equal in
  let reusable =
    Eio.Buf_read.buffered_bytes input = 0
    && (not (has_option "close"))
    && (String.equal version "HTTP/1.1" || has_option "keep-alive")
  in
  Json.parse body |> Disk.unwrap, reusable
;;

let open_channel t ~sw =
  let endpoint = t.endpoint in
  let host =
    match endpoint.peer with
    | Dns host -> Some host
    | Ip _ -> None
  in
  let addresses =
    Eio.Net.getaddrinfo_stream ~service:(Int.to_string endpoint.port) t.net endpoint.host
    |> List.filter ~f:(function
      | `Tcp _ -> true
      | `Unix _ -> false)
  in
  let rec connect = function
    | [] -> raise (Eio.Net.err (Connection_failure No_matching_addresses))
    | address :: rest ->
      (match Eio.Net.connect ~sw t.net address with
       | socket -> socket
       | exception Eio.Io _ when not (List.is_empty rest) -> connect rest)
  in
  let socket = connect addresses in
  match Tls_eio.client_of_flow t.tls ?host socket with
  | tls_flow ->
    { tls_flow; input = Eio.Buf_read.of_flow tls_flow ~max_size:max_header_bytes }
  | exception exn ->
    let backtrace = Stdlib.Printexc.get_raw_backtrace () in
    Eio.Resource.close socket;
    Stdlib.Printexc.raise_with_backtrace exn backtrace
;;

(* Keep the idle allowance shorter than the gateway's header deadline. A proxy
   may still close a socket sooner. An exchange on that socket is never replayed. *)
let max_idle = Mtime.Span.of_uint64_ns 5_000_000_000L

let with_channel t ~sw ~f =
  match t.scope with
  | None ->
    let channel = open_channel t ~sw in
    Exn.protect
      ~f:(fun () -> fst (f channel))
      ~finally:(fun () -> Eio.Resource.close channel.tls_flow)
  | Some scope ->
    Eio.Semaphore.acquire scope.access;
    Exn.protect
      ~finally:(fun () -> Eio.Semaphore.release scope.access)
      ~f:(fun () ->
        Eio.Switch.check scope.sw;
        let idle = scope.idle in
        scope.idle <- None;
        let channel =
          match idle with
          | Some (channel, last_used) ->
            let age = Mtime.span last_used (Eio.Time.Mono.now t.clock) in
            if Mtime.Span.compare age max_idle < 0
            then channel
            else (
              Eio.Resource.close channel.tls_flow;
              open_channel t ~sw:scope.sw)
          | None -> open_channel t ~sw:scope.sw
        in
        Exn.protect
          ~f:(fun () ->
            let result, reusable = f channel in
            if reusable then scope.idle <- Some (channel, Eio.Time.Mono.now t.clock);
            result)
          ~finally:(fun () ->
            if Option.is_none scope.idle then Eio.Resource.close channel.tls_flow))
;;

let exchange t ~sw request ~on_attempt ~decode =
  let body = Json.canonical request in
  let length = String.length body in
  if length > Framing.max_bytes
  then Json.fail Invalid_argument "request exceeds frame limit";
  let endpoint = t.endpoint in
  let headers =
    Http.Header.of_list
      [ "Host", endpoint.host_header
      ; "Authorization", "Bearer " ^ t.token
      ; "Content-Type", "application/json"
      ; "Accept", "application/json"
      ; "Accept-Encoding", "identity"
      ; "Content-Length", Int.to_string length
      ; ("Connection", if Option.is_some t.scope then "keep-alive" else "close")
      ]
    |> Http.Header.to_string
  in
  let request_line = "POST " ^ endpoint.path ^ " HTTP/1.1\r\n" in
  try
    with_channel t ~sw ~f:(fun channel ->
      on_attempt ();
      Eio.Flow.write
        channel.tls_flow
        [ Cstruct.of_string (request_line ^ headers); Cstruct.of_string body ];
      let response, reusable = read_response channel.input in
      decode response, reusable)
  with
  | Tls_eio.Tls_alert _ | Tls_eio.Tls_failure _ ->
    Json.fail Storage_unavailable "TLS authentication or exchange failed"
  | Eio.Buf_read.Buffer_limit_exceeded -> invalid_response "HTTP line exceeds byte limit"
;;
