open Core

module Authority = struct
  type t = string

  let of_string value =
    Json.decode (fun () ->
      if
        String.is_empty value
        || String.length value > 96
        || not
             (String.for_all value ~f:(fun c ->
                Char.is_alphanum c || Char.equal c '-' || Char.equal c '_'))
      then
        Json.fail
          Invalid_argument
          "SSH authority requires 1..96 ASCII letters, digits, hyphens or underscores";
      value)
  ;;

  let command t = "workgraph-rpc-v1 " ^ t

  let greeting t =
    Json.obj [ "workgraph_ssh", Json.string "1"; "authority", Json.string t ]
  ;;
end

type t =
  { host : string
  ; authority : Authority.t
  ; config : string option
  }

let of_string ?config value =
  Json.decode (fun () ->
    Option.iter config ~f:Disk.absolute;
    let host, authority =
      match String.lsplit2 value ~on:'/' with
      | Some pair -> pair
      | None -> Json.fail Invalid_argument "SSH endpoint requires SSH_ALIAS/AUTHORITY"
    in
    if
      String.is_empty host
      || String.length host > 253
      || (not (Char.is_alphanum (String.get host 0)))
      || not
           (String.for_all host ~f:(fun c ->
              Char.is_alphanum c
              || Char.equal c '-'
              || Char.equal c '_'
              || Char.equal c '.'))
    then Json.fail Invalid_argument "invalid SSH host alias";
    { host; authority = Authority.of_string authority |> Disk.unwrap; config })
;;

let to_string t = t.host ^ "/" ^ t.authority
let config t = t.config
let greeting t = Authority.greeting t.authority

let arguments t =
  [ "/usr/bin/ssh"
  ; "-T"
  ; "-o"
  ; "BatchMode=yes"
  ; "-o"
  ; "StrictHostKeyChecking=yes"
  ; "-o"
  ; "ClearAllForwardings=yes"
  ; "-o"
  ; "ForwardAgent=no"
  ; "-o"
  ; "ForwardX11=no"
  ]
  @ Option.value_map t.config ~default:[] ~f:(fun path -> [ "-F"; path ])
  @ [ "--"; t.host; Authority.command t.authority ]
;;
