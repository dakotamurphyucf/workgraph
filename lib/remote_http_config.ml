open Core

type credential =
  | Administrator
  | Scoped of Remote_profile.t

type t =
  { socket : string
  ; authority : string
  ; bind : string
  ; port : int
  ; tls : (string * string) option
  ; credentials : credential String.Map.t
  }

let read_credential ~fs ~authority ~socket json =
  let get key = Json.field json key |> Json.text in
  let digest = get "token_sha256" in
  if
    String.length digest <> 64
    || not
         (String.for_all digest ~f:(function
            | '0' .. '9' | 'a' .. 'f' -> true
            | _ -> false))
  then Json.fail Invalid_argument "token_sha256 requires 64 lowercase hexadecimal digits";
  let credential =
    match get "role" with
    | "admin" ->
      Json.fields json ~allowed:[ "role"; "token_sha256" ];
      Administrator
    | "scoped" ->
      Json.fields json ~allowed:[ "role"; "token_sha256"; "profile" ];
      let profile = Remote_profile.load ~fs (get "profile") in
      if
        not
          (String.equal
             authority
             (Remote_authority.to_string (Remote_profile.authority profile))
           && String.equal socket (Remote_profile.socket profile))
      then
        Json.fail
          Invalid_argument
          "credential profile must name this authority and socket";
      Scoped profile
    | _ -> Json.fail Invalid_argument "credential role must be admin or scoped"
  in
  digest, credential
;;

let load ~fs path =
  let json =
    Remote_profile.read_operator_file ~max_bytes:Framing.max_bytes ~fs path
    |> Json.parse
    |> Disk.unwrap
  in
  Json.fields
    json
    ~allowed:
      [ "socket"
      ; "authority"
      ; "bind"
      ; "port"
      ; "transport"
      ; "certificate_file"
      ; "private_key_file"
      ; "credentials"
      ];
  let get key = Json.field json key |> Json.text in
  let socket = get "socket" in
  Platform.validate_socket_path socket |> Disk.unwrap;
  let authority =
    Remote_authority.of_string (get "authority")
    |> Disk.unwrap
    |> Remote_authority.to_string
  in
  let bind = get "bind" in
  (match Ipaddr.of_string bind with
   | Ok _ -> ()
   | Error _ -> Json.fail Invalid_argument "bind requires a numeric IPv4 or IPv6 address");
  let port =
    match Json.field json "port" with
    | `Number digits
      when String.for_all digits ~f:Char.is_digit && String.length digits <= 5 ->
      let port = Int.of_string digits in
      if port < 1 || port > 65535
      then Json.fail Invalid_argument "port must be between 1 and 65535";
      port
    | _ -> Json.fail Invalid_argument "port must be a JSON integer between 1 and 65535"
  in
  let tls =
    match get "transport" with
    | "tls" ->
      let cert = get "certificate_file"
      and key = get "private_key_file" in
      Disk.absolute cert;
      Disk.absolute key;
      Some (cert, key)
    | "proxy-http" ->
      if
        List.exists [ "certificate_file"; "private_key_file" ] ~f:(fun key ->
          Option.is_some (Json.optional json key))
      then Json.fail Invalid_argument "proxy-http cannot use TLS certificate options";
      None
    | _ -> Json.fail Invalid_argument "transport must be tls or proxy-http"
  in
  let credentials =
    Json.field json "credentials"
    |> Json.list
    |> List.map ~f:(read_credential ~fs ~authority ~socket)
    |> String.Map.of_alist
  in
  match credentials with
  | `Duplicate_key _ -> Json.fail Invalid_argument "credential hashes must be unique"
  | `Ok credentials ->
    if Map.is_empty credentials
    then Json.fail Invalid_argument "at least one credential is required";
    { socket; authority; bind; port; tls; credentials }
;;

let authority t = t.authority
let socket t = t.socket
let bind t = t.bind
let port t = t.port
let tls t = t.tls

let valid_token token =
  let length = String.length token in
  length >= 32
  && length <= 256
  && String.for_all token ~f:(fun c -> Char.is_alphanum c || String.mem "-._~" c)
;;

let authenticate t token =
  if valid_token token then Map.find t.credentials (Json.hash token) else None
;;

let authorize credential request =
  match credential with
  | Administrator -> Ok ()
  | Scoped profile -> Remote_profile.authorize profile request
;;
