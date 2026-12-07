open Core

let usage =
  {|Usage:
  workgraph --version
  workgraph capabilities [ID] [--output json|text]
  workgraph discover "intent" [--limit 5] [--capability ID] [--kind method|helper|workflow]
  workgraph methods [--core] [--output json|text]
  workgraph help METHOD [--brief|--full] [--output json|text]
  workgraph schema [METHOD]
  workgraph fields METHOD
  workgraph serve ABS_REGISTRY ABS_SOCKET [--promote-waiting-reads] [--individual-planning-writes | --group-planning-writes]
    [--planning-group-max-writes N] [--planning-group-max-transaction-bytes BYTES]
    [--planning-group-max-bytes BYTES] [--search-workers 1|2] [--history-durability buffered|durable]
  workgraph serve-http ABS_CONFIG
  workgraph remote-stdio ABS_SSH_PROFILE
  workgraph migrate --from (workspace-6|0.6.2) --source ABS_OLD_ROOT --destination ABS_NEW_ROOT
  workgraph migrate cleanup --stage ABS_STAGE --owner-token TOKEN
  workgraph capacity defaults
  workgraph capacity show --root ABS_ROOT
  workgraph capacity set --root ABS_ROOT --profile ABS_PROFILE
  workgraph call ABS_SOCKET METHOD PARAMS_JSON
  workgraph request [ABS_SOCKET] METHOD [OPTIONS] [--FIELD VALUE ...]
  workgraph METHOD [ABS_SOCKET] [OPTIONS] [--FIELD VALUE ...]
  workgraph FAMILY ACTION... [ABS_SOCKET] [OPTIONS] [--FIELD VALUE ...]
  workgraph retry [ABS_SOCKET] REQUEST_FILE [--timeout SECONDS] [--output text]
  workgraph request wait [ABS_SOCKET] --request-id ID [--wait-ms 30000 --poll-interval-ms 1000]
  workgraph reservation wait [ABS_SOCKET] [OPTIONS] --json-field requests JSON
  workgraph reservation paths wait [ABS_SOCKET] [OPTIONS] --json-field requests JSON
    --request-directory ABS_DIR [--wait-ms 30000 --max-attempts 32 --wait-slice-ms 1000]
  workgraph evidence-run --stage ABS_DIR --cwd ABS_DIR [--source-root ABS_GIT_ROOT]
    [--output-limit BYTES] -- COMMAND ARG...
  workgraph evidence-show --stage ABS_DIR [--stream stdout|stderr] [--tail BYTES]
    [--offset BYTES --length BYTES] [--output json|text|bytes]
  workgraph evidence-clean --stage ABS_DIR --owner-token TOKEN
  workgraph evidence-publish [ABS_SOCKET] --stage ABS_DIR --workspace-id ID
    --actor-id ID --mutation-id ID --resource-id ID --expected-revision N --title TEXT
  workgraph evidence-publish [ABS_SOCKET] --stage ABS_DIR [--timeout SECONDS]
  workgraph init --context ABS_FILE --socket ABS_SOCKET --workspace-id ID
    --actor-id ID --root ABS_ROOT --name NAME [--request-directory ABS_DIR]
    [--start-daemon true --registry ABS_REGISTRY --daemon-log ABS_LOG]

Agent-local defaults:
  --context ABS_FILE            Load explicit endpoint/workspace/actor/run defaults
  --socket ABS_SOCKET           Override context or positional socket
  --ssh SSH_ALIAS/AUTHORITY     Use an authenticated OpenSSH endpoint
  --ssh-config ABS_FILE         Use an explicit local OpenSSH config with --ssh
  --url HTTPS_RPC_URL           Use https://HOST[:port]/rpc/AUTHORITY
  --self                        Select context actor recipient or current run explicitly
  --request-directory ABS_DIR   Journal durable writes before transmission

Request options:
  --output json|text            JSON output (default) or human-readable result
  --timeout SECONDS             Finite exchange timeout (default 300)
  --params-file FILE|-          Read a JSON object (one bounded stdin source)
  --json-field FIELD JSON       Typed parameter
  --field-file FIELD FILE|-     Read exact UTF-8 bytes (including newlines)
  --save-request ABS_FILE       Sync exact retry bytes; identical existing bytes may be reused
  --paginate                   Traverse one supported captured read collection
  --page-limit COUNT           Bound requests (default 100; range 1..1000)
  --total-bytes BYTES          Bound collection JSON (default 16MiB; max 64MiB)

Field names use hyphens or underscores. --workspace-id and --actor-id specify
scope and attribution; --actor and --text are literal payload fields.
Context defaults never select a current ticket. Explicit fields override defaults.
Reissuing generates a new identity when journaling; retry preserves the saved
operation. Only the explicit reservation wait helper creates bounded fresh attempts
after definite contention. Ordinary requests never retry or create a workspace.
HTTPS uses WORKGRAPH_TOKEN_FILE or context token_file and honors SSL_CERT_FILE.
|}
;;

let parse_serve_options arguments =
  let parse_limit flag value =
    match Json.decode (fun () -> Json.integer (Json.string value)) with
    | Ok count when count > 0 -> count
    | Ok _ | Error _ ->
      Json.fail Invalid_argument (flag ^ " requires a positive decimal integer")
  in
  let rec collect options = function
    | [] -> options
    | flag :: rest ->
      if Map.mem options flag
      then Json.fail Invalid_argument ("repeated serve option " ^ flag);
      (match flag with
       | "--promote-waiting-reads"
       | "--group-planning-writes"
       | "--individual-planning-writes" ->
         collect (Map.set options ~key:flag ~data:None) rest
       | "--history-durability" ->
         (match rest with
          | (("durable" | "buffered") as mode) :: tail ->
            collect (Map.set options ~key:flag ~data:(Some mode)) tail
          | _ ->
            Json.fail Invalid_argument "--history-durability requires buffered or durable")
       | "--search-workers"
       | "--planning-group-max-writes"
       | "--planning-group-max-transaction-bytes"
       | "--planning-group-max-bytes" ->
         (match rest with
          | [] -> Json.fail Invalid_argument (flag ^ " requires a value")
          | value :: tail ->
            collect
              (Map.set
                 options
                 ~key:flag
                 ~data:(Some (Int.to_string (parse_limit flag value))))
              tail)
       | _ -> Json.fail Invalid_argument ("unknown serve option " ^ flag))
  in
  let options = collect String.Map.empty arguments in
  let promote_waiting_reads = Map.mem options "--promote-waiting-reads" in
  let history_durability =
    match Map.find options "--history-durability" |> Option.join with
    | Some "durable" -> History_command.Durable
    | _ -> Buffered
  in
  let options = Map.remove options "--history-durability" in
  let limit flag = Option.map (Map.find options flag |> Option.join) ~f:Int.of_string in
  let search_workers = Option.value (limit "--search-workers") ~default:1 in
  if search_workers > 2 then Json.fail Invalid_argument "--search-workers must be 1 or 2";
  let options = Map.remove options "--search-workers" in
  let planning_group_limits =
    if Map.mem options "--individual-planning-writes"
    then (
      if Map.mem options "--group-planning-writes"
      then Json.fail Invalid_argument "conflicting planning write modes";
      if Map.exists options ~f:Option.is_some
      then
        Json.fail
          Invalid_argument
          "group limits conflict with --individual-planning-writes";
      None)
    else
      Planning_group_limits.create
        ?max_members:(limit "--planning-group-max-writes")
        ?max_transaction_bytes:(limit "--planning-group-max-transaction-bytes")
        ?max_frame_bytes:(limit "--planning-group-max-bytes")
        ()
      |> Disk.unwrap
      |> Option.some
  in
  promote_waiting_reads, planning_group_limits, search_workers, history_durability
;;

type options =
  { fields : (string * Jsonaf.t) list
  ; named_fields : string list
  ; self : bool
  ; text : bool
  ; timeout_seconds : float
  ; save_request : string option
  ; request_directory : string option
  ; materialized : bool
  ; paginate : bool
  ; page_limit : int option
  ; total_bytes : int option
  }

let field_name value = String.tr value ~target:'-' ~replacement:'_'

let parse_options ?(on_fields = fun _ -> ()) ~fs ~stdin arguments =
  let rec stdin_consumers = function
    | [] -> 0
    | "--params-file" :: "-" :: rest | "--field-file" :: _ :: "-" :: rest ->
      1 + stdin_consumers rest
    | ("--json-field" | "--field-file") :: _ :: _ :: rest -> stdin_consumers rest
    | ("--self" | "--json" | "--paginate") :: rest -> stdin_consumers rest
    | flag :: _ :: rest when String.is_prefix flag ~prefix:"--" -> stdin_consumers rest
    | _ :: rest -> stdin_consumers rest
  in
  if stdin_consumers arguments > 1
  then Json.fail Invalid_argument "stdin permits exactly one explicit input consumer";
  let read_input file ~operation =
    if String.equal file "-"
    then (
      let max_bytes = 4 * 1024 * 1024 in
      let bytes =
        try Eio.Buf_read.(of_flow stdin ~max_size:(max_bytes + 1) |> take_all) with
        | Eio.Buf_read.Buffer_limit_exceeded ->
          Json.fail Invalid_argument "stdin exceeds 4194304-byte input limit"
      in
      if String.length bytes > max_bytes
      then Json.fail Invalid_argument "stdin exceeds 4194304-byte input limit";
      bytes)
    else Local_file.read Eio.Path.(fs / file) ~operation
  in
  let initial =
    { fields = []
    ; named_fields = []
    ; self = false
    ; text = false
    ; timeout_seconds = 300.
    ; save_request = None
    ; request_directory = None
    ; materialized = false
    ; paginate = false
    ; page_limit = None
    ; total_bytes = None
    }
  in
  let add options key value =
    let key = field_name key in
    if List.Assoc.mem options.fields key ~equal:String.equal
    then Json.fail Invalid_argument ("duplicate CLI field: " ^ key);
    let fields = options.fields @ [ key, value ] in
    on_fields fields;
    { options with fields }
  in
  let rec loop options = function
    | [] -> options
    | "--paginate" :: rest ->
      if options.paginate then Json.fail Invalid_argument "duplicate --paginate option";
      loop { options with paginate = true } rest
    | "--page-limit" :: value :: rest ->
      if Option.is_some options.page_limit
      then Json.fail Invalid_argument "duplicate --page-limit";
      loop { options with page_limit = Some (Json.integer (Json.string value)) } rest
    | "--total-bytes" :: value :: rest ->
      if Option.is_some options.total_bytes
      then Json.fail Invalid_argument "duplicate --total-bytes";
      loop { options with total_bytes = Some (Json.integer (Json.string value)) } rest
    | "--self" :: rest ->
      if options.self then Json.fail Invalid_argument "duplicate --self option";
      loop { options with self = true } rest
    | "--output" :: "text" :: rest -> loop { options with text = true } rest
    | "--output" :: "json" :: rest -> loop { options with text = false } rest
    | "--request-directory" :: directory :: rest ->
      Disk.absolute directory;
      loop { options with request_directory = Some directory } rest
    | "--json" :: rest -> loop { options with text = false } rest
    | "--timeout" :: value :: rest ->
      let timeout_seconds =
        match Float.of_string_opt value with
        | Some value -> value
        | None -> Json.fail Invalid_argument "invalid timeout"
      in
      loop { options with timeout_seconds } rest
    | "--save-request" :: file :: rest ->
      if Option.is_some options.save_request
      then Json.fail Invalid_argument "duplicate save-request option";
      loop { options with save_request = Some file } rest
    | "--params-file" :: file :: rest ->
      let json =
        read_input file ~operation:"read parameter file" |> Json.parse |> Disk.unwrap
      in
      let options =
        match json with
        | `Object fields ->
          List.fold
            fields
            ~init:{ options with materialized = true }
            ~f:(fun o (key, value) -> add o key value)
        | _ -> Json.fail Invalid_argument "parameter file requires an object"
      in
      loop options rest
    | "--json-field" :: key :: value :: rest ->
      loop (add options key (Json.parse value |> Disk.unwrap)) rest
    | "--field-file" :: key :: file :: rest ->
      let bytes = read_input file ~operation:"read field file" in
      if
        not
          (Uutf.String.fold_utf_8
             (fun valid _ -> function
                | `Uchar _ -> valid
                | `Malformed _ -> false)
             true
             bytes)
      then Json.fail Invalid_argument "field file must be UTF-8";
      loop (add { options with materialized = true } key (Json.string bytes)) rest
    | flag :: value :: rest when String.is_prefix flag ~prefix:"--" ->
      let key = field_name (String.drop_prefix flag 2) in
      let options = add options key (Json.string value) in
      loop { options with named_fields = key :: options.named_fields } rest
    | _ -> Json.fail Invalid_argument "malformed CLI options; use --help"
  in
  let options = loop initial arguments in
  if
    (not options.paginate)
    && (Option.is_some options.page_limit || Option.is_some options.total_bytes)
  then Json.fail Invalid_argument "--page-limit/--total-bytes require --paginate";
  options
;;

let render_text value =
  let rec render indent = function
    | `Object fields ->
      List.concat_map fields ~f:(fun (key, value) ->
        match value with
        | `Object _ | `Array _ -> (indent ^ key ^ ":") :: render (indent ^ "  ") value
        | _ -> [ indent ^ key ^ ": " ^ String.concat ~sep:"\n" (render "" value) ])
    | `Array [] -> [ indent ^ "(none)" ]
    | `Array values ->
      List.concat_map values ~f:(fun value ->
        (indent ^ "-") :: render (indent ^ "  ") value)
    | `String value -> [ indent ^ value ]
    | (`Null | `True | `False | `Number _) as value -> [ indent ^ Json.canonical value ]
  in
  let notice =
    match value with
    | `Object fields ->
      (match List.Assoc.find fields "data" ~equal:String.equal with
       | Some (`Object data) ->
         (match List.Assoc.find data "representation" ~equal:String.equal with
          | Some (`String "brief") ->
            [ "PREVIEW: prose and collections may be omitted. Use the listed expansion \
               requests for complete data before acting."
            ]
          | Some _ | None -> [])
       | Some _ | None -> [])
    | _ -> []
  in
  String.concat ~sep:"\n" (notice @ render "" value)
;;

let needs_mutation_id = Cli_mutation_identity.required

(* Help is a local operation. Option values and literal child argv cannot turn
   an execution into help, even when a value happens to be "--help". *)
let normalize_help arguments =
  let rec words reversed = function
    | word :: rest
      when not (String.is_prefix word ~prefix:"--" || Filename.is_absolute word) ->
      words (word :: reversed) rest
    | rest -> List.rev reversed, rest
  in
  let rec help_flag = function
    | [] | "--" :: _ -> false
    | "--help" :: _ -> true
    | ("--json-field" | "--field-file") :: _ :: _ :: rest -> help_flag rest
    | ( "--self"
      | "--json"
      | "--brief"
      | "--full"
      | "--stdout"
      | "--stderr"
      | "--paginate"
      | "--catalog"
      | "--promote-waiting-reads"
      | "--group-planning-writes"
      | "--individual-planning-writes" )
      :: rest -> help_flag rest
    | flag :: _ :: rest when String.is_prefix flag ~prefix:"--" -> help_flag rest
    | _ :: rest -> help_flag rest
  in
  let name names =
    match names with
    | "request" :: (_ :: _ as rest) ->
      (match Cli_reference.resolve_method names with
       | Ok (method_, []) -> method_
       | Ok (_, _ :: _) | Error _ ->
         (match Cli_reference.resolve_method rest with
          | Ok (method_, []) -> method_
          | Ok (_, _ :: _) | Error _ -> String.concat ~sep:"." names))
    | _ -> String.concat ~sep:"." names
  in
  let rec reference_options = function
    | [] | "--" :: _ -> []
    | (("--full" | "--brief") as flag) :: rest -> flag :: reference_options rest
    | "--output" :: value :: rest -> "--output" :: value :: reference_options rest
    | ("--json-field" | "--field-file") :: _ :: _ :: rest -> reference_options rest
    | ( "--self"
      | "--json"
      | "--help"
      | "--stdout"
      | "--stderr"
      | "--paginate"
      | "--catalog"
      | "--promote-waiting-reads"
      | "--group-planning-writes"
      | "--individual-planning-writes" )
      :: rest -> reference_options rest
    | flag :: _ :: rest when String.is_prefix flag ~prefix:"--" -> reference_options rest
    | _ :: rest -> reference_options rest
  in
  match arguments with
  | [ "fields"; "--help" ] -> [ "help"; "fields" ]
  | "help" :: rest | "schema" :: rest | "fields" :: rest ->
    let names, options = words [] rest in
    let prefix = List.hd_exn arguments in
    if List.is_empty names then arguments else prefix :: name names :: options
  | (("discover" | "capabilities") as command) :: rest when help_flag rest ->
    [ "help"; command ]
  | [] | [ "--help" ] -> arguments
  | _ when help_flag arguments ->
    let names, _ =
      match arguments with
      | "request" :: socket :: rest when Filename.is_absolute socket -> words [] rest
      | _ -> words [] arguments
    in
    if List.equal String.equal names [ "methods" ]
    then "methods" :: reference_options arguments
    else if List.is_empty names
    then [ "--help" ]
    else "help" :: name names :: reference_options arguments
  | _ -> arguments
;;

module Output_mode = struct
  type t =
    | Json
    | Text
    | Bytes

  (* Determine routing without consuming files/stdin or treating option values
     and literal child argv as CLI controls. This remains available when context
     loading or option parsing fails before a request can be prepared. *)
  let scan arguments =
    let destination value =
      match Json.parse value with
      | Ok (`String "-") -> true
      | Ok _ | Error _ -> false
    in
    let rec scan words output raw = function
      | [] | "--" :: _ -> List.rev words, output, raw
      | "--output" :: value :: rest -> scan words (Some value) raw rest
      | "--json" :: rest -> scan words (Some "json") raw rest
      | "--destination" :: value :: rest ->
        scan words output (String.equal value "-") rest
      | "--json-field" :: key :: value :: rest ->
        scan
          words
          output
          (if String.equal (field_name key) "destination" then destination value else raw)
          rest
      | "--field-file" :: _ :: _ :: rest -> scan words output raw rest
      | (( "--self"
         | "--help"
         | "--version"
         | "--stdout"
         | "--stderr"
         | "--paginate"
         | "--catalog"
         | "--core"
         | "--brief"
         | "--full" ) as flag)
        :: rest -> scan (flag :: words) output raw rest
      | flag :: _ :: rest when String.is_prefix flag ~prefix:"--" ->
        scan words output raw rest
      | word :: rest -> scan (word :: words) output raw rest
    in
    scan [] None false arguments
  ;;

  let rec download_command = function
    | "resource.download" :: _ | "resource" :: "download" :: _ -> true
    | _ :: rest -> download_command rest
    | [] -> false
  ;;

  let is_download arguments =
    let words, _, _ = scan arguments in
    download_command words
  ;;

  let raw_destination fields =
    match List.Assoc.find fields "destination" ~equal:String.equal with
    | Some (`String "-") -> true
    | Some _ | None -> false
  ;;

  let of_arguments arguments =
    let words, selected, raw = scan arguments in
    let raw_download = raw && download_command words in
    let raw_call =
      let parameters =
        match words with
        | "call" :: socket :: "resource.download" :: params :: _
          when Filename.is_absolute socket -> Some params
        | "call" :: "resource.download" :: params :: _ -> Some params
        | _ -> None
      in
      match parameters with
      | Some params ->
        (match Json.parse params with
         | Ok (`Object fields) -> raw_destination fields
         | Ok _ | Error _ -> false)
      | None -> false
    in
    if raw_download || raw_call
    then Bytes
    else (
      match selected with
      | Some "text" -> Text
      | Some "bytes" ->
        (match words with
         | ("evidence-show" | "evidence.show") :: _ | "evidence" :: "show" :: _ -> Bytes
         | _ -> Json)
      | Some _ -> Json
      | None ->
        (match words with
         | []
         | ( "--help"
           | "--version"
           | "version"
           | "serve"
           | "help"
           | "methods"
           | "discover"
           | "capabilities" )
           :: _
         | ("evidence-show" | "evidence.show") :: _
         | "evidence" :: "show" :: _ -> Text
         | _ -> Json))
  ;;
end

let run_scoped ~sw ~env arguments =
  let fs = (Eio.Stdenv.fs env :> Eio.Fs.dir_ty Eio.Path.t) in
  let output text = Platform.write_string (Eio.Stdenv.stdout env) (text ^ "\n") in
  let diagnostic text = Platform.write_string (Eio.Stdenv.stderr env) (text ^ "\n") in
  let output_mode = ref (Output_mode.of_arguments arguments) in
  let download_command = ref (Output_mode.is_download arguments) in
  let response_id = ref (Json.string "cli") in
  let parse_options ~fs ~stdin arguments =
    let options =
      parse_options
        ~on_fields:(fun fields ->
          if !download_command && Output_mode.raw_destination fields
          then output_mode := Bytes)
        ~fs
        ~stdin
        arguments
    in
    (match !output_mode with
     | Bytes -> ()
     | Json | Text -> output_mode := if options.text then Text else Json);
    options
  in
  let execute ?reservation_wait ?(continuations = true) endpoint options request =
    response_id := Json.field (Protocol.Request.to_json request) "id";
    let method_ = Protocol.Request.method_ request in
    if
      String.equal method_ "resource.download"
      && Option.exists
           (Json.optional (Protocol.Request.params request) "destination")
           ~f:(function
             | `String "-" -> true
             | _ -> false)
    then output_mode := Bytes;
    if
      Option.is_none (Api_catalog.find method_)
      && not
           (List.mem
              [ "resource.upload"; "resource.download" ]
              method_
              ~equal:String.equal)
    then (
      match Cli_reference.resolve_method [ method_ ] with
      | Error problem -> raise (Json.Decode_error problem)
      | Ok (canonical, _) ->
        Json.fail
          Invalid_argument
          ("method is not executable: "
           ^ method_
           ^ "; use "
           ^ canonical
           ^ " for a new request; saved retries never change methods"));
    let pagination =
      if options.paginate
      then
        Some
          (Query_pagination.create
             request
             ~limits:
               (Query_pagination.Limits.create
                  ~max_pages:(Option.value options.page_limit ~default:100)
                  ~max_bytes:
                    (Option.value options.total_bytes ~default:(16 * 1024 * 1024))
                |> Disk.unwrap)
           |> Disk.unwrap)
      else None
    in
    let client =
      Client.connect ~sw ~env endpoint ~timeout_seconds:options.timeout_seconds
      |> Disk.unwrap
    in
    let request =
      Cli_mutation_identity.ensure
        request
        ~random:(Eio.Stdenv.secure_random env)
        ~allow_generate:
          (Option.is_some options.save_request || Option.is_some options.request_directory)
      |> Disk.unwrap
    in
    let reservation_wait =
      Option.map reservation_wait ~f:(fun limits ->
        if options.paginate || Option.is_some options.save_request
        then
          Json.fail
            Invalid_argument
            "reservation wait rejects --paginate/--save-request; use an exclusive \
             --request-directory";
        if Option.is_none options.request_directory
        then
          Json.fail
            Invalid_argument
            "reservation wait requires --request-directory ABS_DIR (or context default)";
        Reservation_wait.create request ~limits |> Disk.unwrap)
    in
    if options.materialized
    then
      Option.iter
        (Api_catalog.find method_)
        ~f:(fun (Api_method.Packed.Pack definition) ->
          ignore
            (Api_codec.decode
               (Api_method.request_codec definition)
               (Protocol.Request.params request)
             |> Disk.unwrap));
    let upload =
      if String.equal (Protocol.Request.method_ request) "resource.upload"
      then
        Some
          (Transfer.Upload_plan.prepare ~fs ~params:(Protocol.Request.params request)
           |> Disk.unwrap)
      else None
    in
    let request =
      match upload with
      | None -> request
      | Some plan ->
        Protocol.Request.with_params request (Transfer.Upload_plan.params plan)
        |> Disk.unwrap
    in
    let download =
      if String.equal method_ "resource.download"
      then
        Some (Transfer.Download.of_params (Protocol.Request.params request) |> Disk.unwrap)
      else None
    in
    let save_request =
      match options.save_request, options.request_directory with
      | _ when Option.is_some reservation_wait -> None
      | Some path, _ -> Some path
      | None, Some directory when needs_mutation_id request ->
        Local_file.require_directory Eio.Path.(fs / directory) ~operation:"save request";
        Some (Request_journal.path request ~directory |> Disk.unwrap)
      | None, _ -> None
    in
    Option.iter save_request ~f:(fun file ->
      Disk.absolute file;
      ignore
        (Request_journal.save
           request
           ~fs
           ~random:(Eio.Stdenv.secure_random env)
           ~destination:file
         |> Disk.unwrap
         : Request_journal.Saved.t);
      diagnostic ("saved_request: " ^ file));
    let raw_download =
      String.equal method_ "resource.download"
      && Option.exists
           (Json.optional (Protocol.Request.params request) "destination")
           ~f:(fun value -> String.equal (Json.text value) "-")
    in
    let incomplete_upload = ref false in
    let incomplete_pagination = ref false in
    let incomplete_wait = ref false in
    let response =
      match upload with
      | None when Option.is_some reservation_wait ->
        let outcome =
          Reservation_wait.run_on
            (Option.value_exn reservation_wait)
            ~env
            endpoint
            ~request_directory:(Option.value_exn options.request_directory)
            ~max_exchange_seconds:options.timeout_seconds
            ~on_saved:(fun path -> diagnostic ("saved_request: " ^ path))
          |> Disk.unwrap
        in
        incomplete_wait := not (Reservation_wait.Outcome.completed outcome);
        Protocol.Success (Reservation_wait.Outcome.to_json outcome)
      | Some plan ->
        let result = Transfer.upload_with_link plan ~client ~fs |> Disk.unwrap in
        (match result with
         | Transfer.Upload_result.Complete _ -> ()
         | Link_failed _ -> incomplete_upload := true);
        Protocol.Success
          (Transfer.Upload_result.envelope result ~request ~saved_request:save_request)
      | None when String.equal (Protocol.Request.method_ request) "resource.download" ->
        let plan = Option.value_exn download in
        let receipt =
          if raw_download
          then (
            match plan.spool with
            | None ->
              Transfer.stream plan ~client ~output:(Eio.Stdenv.stdout env) |> Disk.unwrap
            | Some destination ->
              let receipt =
                Transfer.download
                  { plan with destination; spool = None }
                  ~client
                  ~fs
                  ~random:(Eio.Stdenv.secure_random env)
                |> Disk.unwrap
              in
              Local_file.protect
                ~operation:"copy verified spool"
                ~path:destination
                (fun () ->
                   Eio.Path.with_open_in
                     Eio.Path.(fs / destination)
                     (fun source -> Eio.Flow.copy source (Eio.Stdenv.stdout env)))
              |> Disk.unwrap;
              receipt)
          else
            Transfer.download plan ~client ~fs ~random:(Eio.Stdenv.secure_random env)
            |> Disk.unwrap
        in
        Protocol.Success (receipt |> Api_response.project Value |> Api_response.to_json)
      | None ->
        (match pagination with
         | None -> Client.execute client request |> Disk.unwrap
         | Some plan ->
           let collection = Query_pagination.run plan ~client |> Disk.unwrap in
           incomplete_pagination := not (Query_pagination.Collection.complete collection);
           Protocol.Success (Query_pagination.Collection.to_json collection))
    in
    let response =
      match response, pagination with
      | Success value, None
        when continuations && Query_pagination.Continuation.supports request ->
        let continuation =
          Query_pagination.Continuation.of_response request ~response:value |> Disk.unwrap
        in
        let fields = function
          | `Object fields -> fields
          | _ -> assert false
        in
        let meta = Json.field value "meta" |> fields in
        let meta =
          Json.obj
            (List.Assoc.add
               meta
               ~equal:String.equal
               "pagination"
               (Query_pagination.Continuation.to_json continuation))
        in
        Protocol.Success
          (Json.obj (List.Assoc.add (fields value) ~equal:String.equal "meta" meta))
      | (Success _ | Failure _), _ -> response
    in
    (match response with
     | Success value
       when needs_mutation_id request
            && (not !incomplete_upload)
            && Option.is_none reservation_wait ->
       let envelope = Api_response.of_json value |> Disk.unwrap in
       if String.equal (Protocol.Request.method_ request) "ticket.claim_next"
       then
         ignore
           (Mutation_acknowledgement.of_response envelope ~method_:"ticket.claim_next"
            |> Disk.unwrap
            : Mutation_acknowledgement.t)
       else (
         let params = Protocol.Request.params request in
         match Protocol.Request.method_ request with
         | "session.append" ->
           History_api.validate_append_acknowledgement ~params envelope |> Disk.unwrap
         | _ -> Api_response.require_durable envelope |> Disk.unwrap)
     | Success _ | Failure _ -> ());
    if raw_download
    then (
      match response with
      | Success value ->
        diagnostic (Json.canonical (Protocol.response_json request (Success value)))
      | Failure error -> diagnostic (Json.canonical (Problem.to_json error)))
    else if options.text
    then (
      match response with
      | Success value -> output (render_text value)
      | Failure error -> diagnostic (Json.canonical (Problem.to_json error)))
    else output (Json.canonical (Protocol.response_json request response));
    match response with
    | Success _ ->
      if !incomplete_upload || !incomplete_pagination || !incomplete_wait then 1 else 0
    | Failure _ -> 1
  in
  let context = ref None in
  let request ?reservation_wait ?(continuations = true) endpoint method_ options =
    let method_ = Cli_reference.canonical_method_name method_ in
    if
      String.equal method_ "resource.download"
      && Option.exists
           (List.Assoc.find options.fields "destination" ~equal:String.equal)
           ~f:(function
           | `String "-" -> true
           | _ -> false)
    then output_mode := Bytes;
    let options =
      if options.self
      then
        { options with
          fields =
            Cli_context.apply_self !context ~method_ ~fields:options.fields |> Disk.unwrap
        }
      else options
    in
    let options =
      match Api_catalog.find method_ with
      | None -> options
      | Some (Api_method.Packed.Pack method_definition) ->
        let codec = Api_method.request_codec method_definition in
        List.iter options.named_fields ~f:(fun key ->
          if
            List.mem [ "start_daemon"; "registry"; "daemon_log" ] key ~equal:String.equal
            && not
                 (List.mem
                    (Api_codec.field_names codec |> Option.value_exn)
                    key
                    ~equal:String.equal)
          then
            Json.fail
              Invalid_argument
              (sprintf
                 "--%s is a setup option; run workgraph init (or bootstrap) first, then \
                  call %s with --context. See workgraph help init."
                 (String.tr key ~target:'_' ~replacement:'-')
                 method_));
        { options with
          fields =
            List.map options.fields ~f:(fun (key, value) ->
              if List.mem options.named_fields key ~equal:String.equal
              then
                key, Api_codec.cli_value codec ~field:key (Json.text value) |> Disk.unwrap
              else key, value)
        }
    in
    let fields =
      Option.value_map !context ~default:options.fields ~f:(fun context ->
        let method_ =
          if
            String.equal method_ "resource.publish_text"
            || String.equal method_ "template.publish"
          then "resource.put_text"
          else method_
        in
        Cli_context.apply context ~method_ ~fields:options.fields)
    in
    let options =
      { options with
        fields
      ; request_directory =
          (match options.request_directory with
           | Some _ as directory -> directory
           | None -> Option.bind !context ~f:Cli_context.request_directory)
      }
    in
    let method_, parameters =
      if String.equal method_ "template.publish"
      then (
        if options.paginate || Option.is_some reservation_wait
        then
          Json.fail
            Invalid_argument
            "template.publish does not admit read pagination or reservation waiting";
        let publication =
          Template_publication.of_params (Json.obj options.fields) |> Disk.unwrap
        in
        let client =
          Client.connect ~sw ~env endpoint ~timeout_seconds:options.timeout_seconds
          |> Disk.unwrap
        in
        let prepared =
          Template_publication.prepare publication ~fetch:(Client.invoke client)
          |> Disk.unwrap
        in
        Protocol.Request.method_ prepared, Protocol.Request.params prepared)
      else if String.equal method_ "resource.publish_text"
      then
        ( "transaction.apply"
        , Text_publication.of_params (Json.obj options.fields)
          |> Disk.unwrap
          |> Text_publication.params )
      else method_, Json.obj options.fields
    in
    let value =
      Protocol.Request.create ~id:"cli" ~method_ ~params:parameters |> Disk.unwrap
    in
    execute ?reservation_wait ~continuations endpoint options value
  in
  let result =
    Disk.protect (fun () ->
      let rec select context_file endpoint ssh_config reversed = function
        | "--" :: rest ->
          context_file, endpoint, ssh_config, List.rev reversed @ ("--" :: rest)
        | "--context" :: path :: rest ->
          if Option.is_some context_file
          then Json.fail Invalid_argument "duplicate context";
          Disk.absolute path;
          select (Some path) endpoint ssh_config reversed rest
        | "--socket" :: path :: rest ->
          if Option.is_some endpoint
          then Json.fail Invalid_argument "supply only one of --socket, --ssh or --url";
          Disk.absolute path;
          select context_file (Some (`Socket path)) ssh_config reversed rest
        | "--ssh" :: value :: rest ->
          if Option.is_some endpoint
          then Json.fail Invalid_argument "supply only one of --socket, --ssh or --url";
          select context_file (Some (`Ssh value)) ssh_config reversed rest
        | "--url" :: value :: rest ->
          if Option.is_some endpoint
          then Json.fail Invalid_argument "supply only one of --socket, --ssh or --url";
          select context_file (Some (`Https value)) ssh_config reversed rest
        | "--ssh-config" :: path :: rest ->
          if Option.is_some ssh_config
          then Json.fail Invalid_argument "duplicate SSH config";
          Disk.absolute path;
          select context_file endpoint (Some path) reversed rest
        | (("--json-field" | "--field-file") as flag) :: key :: value :: rest ->
          select context_file endpoint ssh_config (value :: key :: flag :: reversed) rest
        | (( "--json"
           | "--help"
           | "--version"
           | "--self"
           | "--stdout"
           | "--stderr"
           | "--paginate"
           | "--catalog" ) as flag)
          :: rest -> select context_file endpoint ssh_config (flag :: reversed) rest
        | flag :: value :: rest when String.is_prefix flag ~prefix:"--" ->
          select context_file endpoint ssh_config (value :: flag :: reversed) rest
        | value :: rest ->
          select context_file endpoint ssh_config (value :: reversed) rest
        | [] -> context_file, endpoint, ssh_config, List.rev reversed
      in
      let context_file, endpoint_override, ssh_config, arguments =
        select None None None [] arguments
      in
      let endpoint_override : Client.endpoint option =
        match endpoint_override, ssh_config with
        | Some (`Socket path), None -> Some (Unix_socket path)
        | Some (`Ssh value), config ->
          Some (Ssh (Ssh_endpoint.of_string ?config value |> Disk.unwrap))
        | Some (`Https value), None ->
          Some (Https (Http_endpoint.of_string value |> Disk.unwrap))
        | None, None -> None
        | (None | Some (`Socket _ | `Https _)), Some _ ->
          Json.fail Invalid_argument "--ssh-config requires --ssh"
      in
      let arguments = normalize_help arguments in
      output_mode := Output_mode.of_arguments arguments;
      download_command := Output_mode.is_download arguments;
      let offline =
        match arguments with
        | []
        | [ "--help" ]
        | [ "--version" ]
        | [ "version" ]
        | "help" :: _
        | "methods" :: _
        | "discover" :: _
        | "capabilities" :: _
        | "schema" :: _
        | "fields" :: _
        | "journal" :: _
        | "migrate" :: _
        | ("capacity" | "capacity.defaults" | "capacity.show" | "capacity.set") :: _
        | ("journal.inspect" | "journal.list") :: _
        | [ ("init" | "bootstrap"); "--help" ]
        | ("evidence-show" | "evidence.show" | "evidence-clean" | "evidence.clean") :: _
        | "evidence" :: ("show" | "clean") :: _ -> true
        | _ -> false
      in
      context
      := if offline
         then None
         else
           Option.bind context_file ~f:(fun path ->
             if
               List.mem
                 [ "init"; "bootstrap" ]
                 (Option.value (List.hd arguments) ~default:"")
                 ~equal:String.equal
               &&
               match Eio.Path.kind ~follow:false Eio.Path.(fs / path) with
               | `Not_found -> true
               | _ -> false
             then None
             else Some (Cli_context.load ~fs path |> Disk.unwrap));
      let default_endpoint =
        match endpoint_override with
        | Some _ as endpoint -> endpoint
        | None -> Option.map !context ~f:Cli_context.endpoint
      in
      let positional_socket path =
        match endpoint_override with
        | Some (Ssh _ | Https _) ->
          Json.fail
            Invalid_argument
            "positional Unix socket cannot be used with --ssh or --url"
        | Some (Unix_socket _ as endpoint) -> endpoint
        | None -> Unix_socket path
      in
      let with_endpoint rest =
        match rest with
        | socket :: rest when Filename.is_absolute socket ->
          positional_socket socket, rest
        | rest ->
          (match default_endpoint with
           | Some endpoint -> endpoint, rest
           | None ->
             Json.fail
               Invalid_argument
               "supply an absolute socket, --context, --ssh or --url")
      in
      match arguments with
      | "request.wait" :: rest | "request" :: "wait" :: rest ->
        let endpoint, rest = with_endpoint rest in
        let options = parse_options ~fs ~stdin:(Eio.Stdenv.stdin env) rest in
        if
          options.self
          || options.paginate
          || Option.is_some options.save_request
          || Option.is_some options.request_directory
        then
          Json.fail
            Invalid_argument
            "request wait is read-only; --self, journal and pagination options do not \
             apply";
        let fields =
          Option.value_map !context ~default:options.fields ~f:(fun context ->
            Cli_context.apply context ~method_:"request.get" ~fields:options.fields)
        in
        List.iter fields ~f:(fun (key, _) ->
          if
            not
              (List.mem
                 [ "workspace_id"; "request_id"; "wait_ms"; "poll_interval_ms" ]
                 key
                 ~equal:String.equal)
          then Json.fail Invalid_argument ("unknown request wait field: " ^ key));
        let params = Json.obj fields in
        let number field default =
          Option.value_map (Json.optional params field) ~default ~f:Json.integer
        in
        let plan =
          Request_wait.create
            ~workspace:(Id.Workspace.t_of_jsonaf (Json.field params "workspace_id"))
            ~request:
              (Communication_id.Request.t_of_jsonaf (Json.field params "request_id"))
            ~timeout_ms:(number "wait_ms" 30000)
            ~poll_interval_ms:(number "poll_interval_ms" 1000)
          |> Disk.unwrap
        in
        let result =
          Request_wait.run_on
            plan
            ~env
            endpoint
            ~max_exchange_seconds:options.timeout_seconds
          |> Disk.unwrap
        in
        let value = Request_wait.Outcome.to_json result in
        if options.text
        then output (render_text value)
        else (
          let request =
            Protocol.Request.create ~id:"cli" ~method_:"request.wait" ~params
            |> Disk.unwrap
          in
          output (Json.canonical (Protocol.response_json request (Success value))));
        if Request_wait.Outcome.resolved result then 0 else 1
      | ("reservation-wait" | "reservation.wait") :: rest
      | "reservation" :: "wait" :: rest
      | "reservation" :: "paths" :: "wait" :: rest
      | "reservation.paths.wait" :: rest ->
        let paths =
          match arguments with
          | "reservation" :: "paths" :: "wait" :: _ | "reservation.paths.wait" :: _ ->
            true
          | _ -> false
        in
        let endpoint, rest = with_endpoint rest in
        let rec extract bounds reversed = function
          | [] -> bounds, List.rev reversed
          | (("--wait-ms" | "--max-attempts" | "--wait-slice-ms") as key) :: value :: rest
            ->
            if Map.mem bounds key
            then Json.fail Invalid_argument ("duplicate reservation wait option: " ^ key);
            extract
              (Map.set bounds ~key ~data:(Json.integer (Json.string value)))
              reversed
              rest
          | (("--json-field" | "--field-file") as flag) :: key :: value :: rest ->
            extract bounds (value :: key :: flag :: reversed) rest
          | flag :: value :: rest
            when String.is_prefix flag ~prefix:"--"
                 && not
                      (List.mem
                         [ "--self"; "--json"; "--paginate" ]
                         flag
                         ~equal:String.equal) ->
            extract bounds (value :: flag :: reversed) rest
          | value :: rest -> extract bounds (value :: reversed) rest
        in
        let bounds, rest = extract String.Map.empty [] rest in
        let bound name default = Option.value (Map.find bounds name) ~default in
        let limits =
          Reservation_wait.Limits.create
            ~timeout_ms:(bound "--wait-ms" 30000)
            ~max_attempts:(bound "--max-attempts" 32)
            ~wait_slice_ms:(bound "--wait-slice-ms" 1000)
          |> Disk.unwrap
        in
        request
          ~reservation_wait:limits
          endpoint
          (if paths then "reservation.paths.acquire" else "reservation.acquire")
          (parse_options ~fs ~stdin:(Eio.Stdenv.stdin env) rest)
      | [ "capacity"; "defaults" ] | [ "capacity.defaults" ] ->
        Admission.Profile.default
        |> Api_codec.encode Admission.Profile.codec
        |> Disk.unwrap
        |> Json.canonical
        |> output;
        0
      | [ "capacity"; "show"; "--root"; root ] | [ "capacity.show"; "--root"; root ] ->
        Store.read_capacity ~fs ~root
        |> Disk.unwrap
        |> Api_codec.encode Admission.Profile.codec
        |> Disk.unwrap
        |> Json.canonical
        |> output;
        0
      | [ "capacity"; "set"; "--root"; root; "--profile"; file ]
      | [ "capacity"; "set"; "--profile"; file; "--root"; root ]
      | [ "capacity.set"; "--root"; root; "--profile"; file ]
      | [ "capacity.set"; "--profile"; file; "--root"; root ] ->
        Disk.absolute file;
        let profile =
          Disk.read_with_limit Eio.Path.(fs / file) ~max_bytes:16_384
          |> Json.parse
          |> Disk.unwrap
          |> Api_codec.decode Admission.Profile.codec
          |> Disk.unwrap
        in
        Eio.Switch.run (fun sw -> Store.set_capacity ~sw ~fs ~root profile |> Disk.unwrap);
        Api_codec.encode Admission.Profile.codec profile
        |> Disk.unwrap
        |> Json.canonical
        |> output;
        0
      | ("capacity" | "capacity.defaults" | "capacity.show" | "capacity.set") :: _ ->
        Json.fail
          Invalid_argument
          "see workgraph help capacity for offline capacity options"
      | "migrate" :: rest ->
        let cleanup, rest =
          match rest with
          | "cleanup" :: rest -> true, rest
          | rest -> false, rest
        in
        let rec fields acc = function
          | [] -> acc
          | key :: value :: rest
            when List.mem
                   (if cleanup
                    then [ "--stage"; "--owner-token" ]
                    else [ "--from"; "--source"; "--destination" ])
                   key
                   ~equal:String.equal ->
            if Map.mem acc key
            then Json.fail Invalid_argument ("duplicate migration option: " ^ key);
            fields (Map.set acc ~key ~data:value) rest
          | _ ->
            Json.fail
              Invalid_argument
              "see workgraph help migrate for offline migration options"
        in
        let fields = fields String.Map.empty rest in
        let required key =
          match Map.find fields key with
          | Some value -> value
          | None -> Json.fail Invalid_argument ("migration requires " ^ key)
        in
        let value =
          if cleanup
          then (
            Migration.cleanup
              ~fs
              ~stage:(required "--stage")
              ~owner_token:(required "--owner-token")
            |> Disk.unwrap;
            Json.obj [ "cleaned", `True ])
          else (
            let format =
              match required "--from" with
              | "0.6.2" -> Migration.Release_062
              | "workspace-6" -> Migration.Workspace_6
              | _ ->
                Json.fail Unsupported_version "use --from workspace-6 or --from 0.6.2"
            in
            Eio.Switch.run (fun sw ->
              Migration.from_format
                ~format
                ~sw
                ~fs
                ~random:(Eio.Stdenv.secure_random env)
                ~source:(required "--source")
                ~destination:(required "--destination")
              |> Disk.unwrap
              |> Migration.to_json))
        in
        output (Json.canonical value);
        0
      | ("evidence-show" | "evidence.show") :: rest | "evidence" :: "show" :: rest ->
        let rec parse fields = function
          | [] -> fields
          | "--stdout" :: rest -> parse (add fields "--stream" "stdout") rest
          | "--stderr" :: rest -> parse (add fields "--stream" "stderr") rest
          | (("--stage" | "--stream" | "--offset" | "--length" | "--tail" | "--output") as
             key)
            :: value
            :: rest -> parse (add fields key value) rest
          | _ ->
            Json.fail
              Invalid_argument
              "evidence-show options: --stage ABS, --stream stdout|stderr, --offset \
               BYTES, --length BYTES or --tail BYTES, --output json|text|bytes"
        and add fields key value =
          if Map.mem fields key
          then Json.fail Invalid_argument ("duplicate inspection option: " ^ key);
          Map.set fields ~key ~data:value
        in
        let fields = parse String.Map.empty rest in
        let value key default = Option.value (Map.find fields key) ~default in
        let directory = value "--stage" "" in
        Disk.absolute directory;
        let stream =
          match value "--stream" "stdout" with
          | "stdout" -> Execution_inspect.Stream.Stdout
          | "stderr" -> Stderr
          | _ -> Json.fail Invalid_argument "inspection stream must be stdout or stderr"
        in
        let number key default = Json.integer (Json.string (value key default)) in
        let selection =
          match Map.find fields "--tail" with
          | Some length ->
            if Map.mem fields "--offset" || Map.mem fields "--length"
            then
              Json.fail Invalid_argument "--tail cannot combine with --offset or --length";
            Execution_inspect.Selection.tail ~length:(Json.integer (Json.string length))
            |> Disk.unwrap
          | None ->
            Execution_inspect.Selection.range
              ~offset:(number "--offset" "0")
              ~length:(number "--length" "4096")
            |> Disk.unwrap
        in
        let stage = Execution_stage.load ~fs ~directory |> Disk.unwrap in
        let capture =
          match Execution_stage.state stage with
          | Finished capture -> capture
          | Unfinished _ ->
            Json.fail Conflict "execution is unfinished; no output capture available"
        in
        let view = Execution_inspect.create capture ~stream ~selection |> Disk.unwrap in
        (match value "--output" "text" with
         | "text" -> output (Execution_inspect.to_text view)
         | "json" -> output (Json.canonical (Execution_inspect.to_json view))
         | "bytes" ->
           Platform.write_string (Eio.Stdenv.stdout env) (Execution_inspect.bytes view);
           diagnostic (Json.canonical (Execution_inspect.to_json view))
         | _ -> Json.fail Invalid_argument "inspection output must be json, text or bytes");
        0
      | ("evidence-clean" | "evidence.clean") :: rest | "evidence" :: "clean" :: rest ->
        let rec parse directory token = function
          | [] -> directory, token
          | "--stage" :: path :: rest when Option.is_none directory ->
            parse (Some path) token rest
          | "--owner-token" :: value :: rest when Option.is_none token ->
            parse directory (Some value) rest
          | _ ->
            Json.fail
              Invalid_argument
              "evidence-clean requires only --stage ABS and --owner-token TOKEN"
        in
        let directory, token = parse None None rest in
        let directory, owner_token =
          match directory, token with
          | Some path, Some token -> path, token
          | _ ->
            Json.fail
              Invalid_argument
              "evidence-clean requires --stage ABS and --owner-token TOKEN"
        in
        Execution_stage.cleanup ~fs ~directory ~owner_token |> Disk.unwrap;
        output
          (Json.canonical (Json.obj [ "stage", Json.string directory; "cleaned", `True ]));
        0
      | "evidence-run" :: rest ->
        let plan = Execution_cli.of_arguments rest |> Disk.unwrap in
        let summary, code = Execution_cli.run plan ~env |> Disk.unwrap in
        output (Json.canonical summary);
        code
      | "evidence-publish" :: rest ->
        let endpoint, rest = with_endpoint rest in
        let options = parse_options ~fs ~stdin:(Eio.Stdenv.stdin env) rest in
        if options.self
        then Json.fail Invalid_argument "--self is unsupported for evidence-publish";
        let directory =
          match List.Assoc.find options.fields "stage" ~equal:String.equal with
          | None -> Json.fail Invalid_argument "evidence-publish requires --stage"
          | Some value -> Json.text value
        in
        Disk.absolute directory;
        let fields = List.Assoc.remove options.fields "stage" ~equal:String.equal in
        let saved = Filename.concat directory "publication.json" in
        let publication =
          match
            Local_file.protect
              ~operation:"inspect publication intent"
              ~path:saved
              (fun () -> Eio.Path.kind ~follow:false Eio.Path.(fs / saved))
            |> Disk.unwrap
          with
          | `Not_found ->
            let fields =
              Option.value_map !context ~default:fields ~f:(fun context ->
                Cli_context.apply context ~method_:"resource.upload" ~fields)
            in
            let stage = Execution_stage.load ~fs ~directory |> Disk.unwrap in
            Execution_publication.prepare
              stage
              ~fs
              ~random:(Eio.Stdenv.secure_random env)
              ~params:(Json.obj fields)
            |> Disk.unwrap
          | _ ->
            if not (List.is_empty fields)
            then
              Json.fail
                Invalid_argument
                "publication already saved; retry with --stage and transport/output \
                 options only";
            Execution_publication.load ~fs ~directory |> Disk.unwrap
        in
        response_id
        := Json.field
             (Protocol.Request.to_json (Execution_publication.request publication))
             "id";
        diagnostic ("saved_request: " ^ Execution_publication.saved_request publication);
        let request_directory =
          match options.request_directory with
          | Some _ as directory -> directory
          | None -> Option.bind !context ~f:Cli_context.request_directory
        in
        let journal =
          match options.save_request, request_directory with
          | Some destination, _ -> Some destination
          | None, Some directory ->
            Some (Execution_publication.journal_path publication ~directory |> Disk.unwrap)
          | None, None -> None
        in
        Option.iter journal ~f:(fun destination ->
          Execution_publication.journal
            publication
            ~fs
            ~random:(Eio.Stdenv.secure_random env)
            ~destination
          |> Disk.unwrap;
          diagnostic ("saved_request: " ^ destination));
        let client =
          Client.connect ~sw ~env endpoint ~timeout_seconds:options.timeout_seconds
          |> Disk.unwrap
        in
        let result =
          Execution_publication.publish_with_link publication ~client ~fs |> Disk.unwrap
        in
        let receipt =
          Transfer.Upload_result.envelope
            result
            ~request:(Execution_publication.request publication)
            ~saved_request:(Some (Execution_publication.saved_request publication))
        in
        output
          (if options.text
           then render_text receipt
           else
             Protocol.response_json
               (Execution_publication.request publication)
               (Protocol.Success receipt)
             |> Json.canonical);
        (match result with
         | Transfer.Upload_result.Complete _ -> 0
         | Link_failed _ -> 1)
      | [] | [ "--help" ] | [ "help" ] ->
        output usage;
        0
      | "journal" :: (("inspect" | "list") as operation) :: path :: rest
      | (("journal.inspect" | "journal.list") as operation) :: path :: rest ->
        let operation =
          if String.is_prefix operation ~prefix:"journal."
          then String.drop_prefix operation 8
          else operation
        in
        let rec validate = function
          | [] -> ()
          | "--output" :: ("json" | "text") :: rest -> validate rest
          | "--json" :: rest -> validate rest
          | ("--after" | "--limit" | "--max-bytes") :: _ :: rest
            when String.equal operation "list" -> validate rest
          | _ ->
            Json.fail
              Invalid_argument
              "journal options: --output json|text; list also accepts --after, --limit \
               and --max-bytes"
        in
        validate rest;
        let options = parse_options ~fs ~stdin:(Eio.Stdenv.stdin env) rest in
        if
          options.self
          || options.paginate
          || Option.is_some options.save_request
          || Option.is_some options.request_directory
        then
          Json.fail
            Invalid_argument
            "journal inspection accepts only output and explicit listing limits";
        let params = Json.obj options.fields in
        let value =
          if String.equal operation "inspect"
          then (
            Json.fields params ~allowed:[];
            Request_journal.inspect path ~fs
            |> Disk.unwrap
            |> Request_journal.Entry.to_json)
          else (
            Json.fields params ~allowed:[ "after"; "limit"; "max_bytes" ];
            Request_journal.list
              path
              ~fs
              ~after:(Option.map (Json.optional params "after") ~f:Json.text)
              ~limit:
                (Option.value_map
                   (Json.optional params "limit")
                   ~default:100
                   ~f:Json.integer)
              ~max_bytes:
                (Option.value_map
                   (Json.optional params "max_bytes")
                   ~default:(16 * 1024 * 1024)
                   ~f:Json.integer)
            |> Disk.unwrap
            |> Request_journal.Page.to_json)
        in
        output (if options.text then Json.pretty value else Json.canonical value);
        0
      | [ "version" ] | [ "--version" ] ->
        output Version.value;
        0
      | ("discover" | "capabilities") :: _ ->
        output (Cli_discovery.run arguments |> Disk.unwrap);
        0
      | "fields" :: rest ->
        let method_name =
          match rest with
          | [ name ] -> name
          | _ ->
            Json.fail Invalid_argument "fields requires exactly one daemon method name"
        in
        output
          (Cli_reference.field_descriptors ~method_name |> Disk.unwrap |> Json.canonical);
        0
      | "schema" :: rest ->
        let method_name =
          match rest with
          | [] -> None
          | [ name ] -> Some name
          | _ -> Json.fail Invalid_argument "schema accepts at most one method name"
        in
        output (Cli_reference.schema ~method_name () |> Disk.unwrap |> Json.canonical);
        0
      | "methods" :: _ | "help" :: _ ->
        let method_name, options =
          match arguments with
          | "methods" :: rest -> None, rest
          | "help" :: name :: rest -> Some name, rest
          | _ -> Json.fail Invalid_argument "help requires a method name"
        in
        let rec parse options json core detail =
          match options with
          | [] -> json, core, detail
          | "--output" :: "text" :: rest -> parse rest false core detail
          | "--output" :: "json" :: rest -> parse rest true core detail
          | "--core" :: rest when Option.is_none method_name ->
            parse rest json true detail
          | "--brief" :: rest when Option.is_some method_name ->
            parse rest json core Cli_reference.Detail.Brief
          | "--full" :: rest when Option.is_some method_name ->
            parse rest json core Cli_reference.Detail.Full
          | _ ->
            Json.fail
              Invalid_argument
              "reference options: methods --core; help METHOD --brief|--full; --output \
               json|text"
        in
        let json, core, detail = parse options false false Cli_reference.Detail.Brief in
        output
          (if json
           then
             Cli_reference.schema ~core ~method_name () |> Disk.unwrap |> Json.canonical
           else Cli_reference.help ~detail ~core ~method_name () |> Disk.unwrap);
        0
      | [ ("init" | "bootstrap"); "--help" ] ->
        output Cli_bootstrap.help;
        0
      | ("init" | "bootstrap") :: rest ->
        let options = parse_options ~fs ~stdin:(Eio.Stdenv.stdin env) rest in
        if options.self then Json.fail Invalid_argument "--self is unsupported for init";
        if Option.is_some options.save_request
        then
          Json.fail
            Invalid_argument
            "init saves administrative requests beside its context; --save-request is \
             not accepted";
        let context_file =
          match context_file with
          | Some path -> path
          | None -> Json.fail Invalid_argument "init requires --context"
        in
        let socket =
          match default_endpoint with
          | Some (Unix_socket socket) -> socket
          | Some (Ssh _ | Https _) ->
            Json.fail
              Invalid_argument
              "init uses a local Unix socket; use a remote context file"
          | None -> Json.fail Invalid_argument "init requires --socket"
        in
        let plan =
          Cli_bootstrap.create
            ~context_file
            ~socket
            ~previous:!context
            ~fields:options.fields
            ~request_directory:options.request_directory
            ~timeout_seconds:options.timeout_seconds
          |> Disk.unwrap
        in
        let value =
          Cli_bootstrap.run plan ~env ~on_saved_request:(fun path ->
            diagnostic ("saved_request: " ^ path))
          |> Disk.unwrap
        in
        output (if options.text then render_text value else Json.canonical value);
        0
      | "serve" :: registry :: socket :: flags ->
        let ( promote_waiting_reads
            , planning_group_limits
            , search_workers
            , history_durability )
          =
          parse_serve_options flags
        in
        Service.run_with_history_policy
          ~history_durability
          ~search_workers
          ~planning_group_limits
          ~promote_waiting_reads
          ~env
          ~registry
          ~socket;
        0
      | [ "serve-http"; config ] ->
        Remote_http_server.run ~env ~config |> Disk.unwrap;
        0
      | [ "remote-stdio"; profile ] ->
        (match Remote_bridge.run ~env ~profile with
         | Ok () -> 0
         | Error problem ->
           diagnostic (Json.canonical (Problem.to_json problem));
           1)
      | "call" :: rest ->
        let endpoint, rest = with_endpoint rest in
        (match rest with
         | method_ :: params :: rest ->
           let fields =
             match Json.parse params |> Disk.unwrap with
             | `Object fields -> fields
             | _ -> Json.fail Invalid_argument "call parameters require an object"
           in
           let options = parse_options ~fs ~stdin:(Eio.Stdenv.stdin env) rest in
           if not (List.is_empty options.fields)
           then
             Json.fail Invalid_argument "call fields must be supplied in its JSON object";
           request ~continuations:false endpoint method_ { options with fields }
         | _ -> Json.fail Invalid_argument "call requires method and JSON parameters")
      | "retry" :: rest
      | "resource" :: "upload-abort" :: rest
      | "resource.upload-abort" :: rest ->
        let abort_upload =
          match arguments with
          | "resource" :: "upload-abort" :: _ | "resource.upload-abort" :: _ -> true
          | _ -> false
        in
        let endpoint, rest =
          match rest with
          | socket :: file :: rest
            when Filename.is_absolute socket && not (String.is_prefix file ~prefix:"--")
            -> positional_socket socket, file :: rest
          | rest ->
            (match default_endpoint with
             | Some endpoint -> endpoint, rest
             | None ->
               Json.fail
                 Invalid_argument
                 "retry requires a socket, --context, --ssh or --url")
        in
        let file, rest =
          match rest with
          | file :: rest -> file, rest
          | [] -> Json.fail Invalid_argument "retry requires a request file"
        in
        let rec validate_retry_options = function
          | [] -> ()
          | "--timeout" :: _ :: rest
          | "--output" :: ("json" | "text") :: rest
          | "--json" :: rest -> validate_retry_options rest
          | _ ->
            Json.fail
              Invalid_argument
              "retry cannot change or resave request parameters; only --timeout and \
               --output json|text are accepted"
        in
        validate_retry_options rest;
        let options = parse_options ~fs ~stdin:(Eio.Stdenv.stdin env) rest in
        if
          (not (List.is_empty options.fields))
          || options.self
          || Option.is_some options.save_request
          || Option.is_some options.request_directory
        then Json.fail Invalid_argument "retry cannot change or resave request parameters";
        let request_json =
          Local_file.read Eio.Path.(fs / file) ~operation:"read retry request"
          |> Json.parse
          |> Disk.unwrap
        in
        response_id
        := Option.value (Protocol.server_request_id request_json) ~default:`Null;
        let request = Protocol.Request.of_json request_json |> Disk.unwrap in
        if abort_upload
        then (
          if not (String.equal (Protocol.Request.method_ request) "resource.upload")
          then
            Json.fail
              Invalid_argument
              "upload-abort requires a saved resource.upload plan";
          let params = Protocol.Request.params request in
          Option.iter !context ~f:(fun context ->
            let scope = Cli_context.to_json context in
            List.iter [ "workspace_id"; "actor_id" ] ~f:(fun field ->
              match Json.optional scope field with
              | Some expected
                when not
                       (String.equal
                          (Json.text expected)
                          (Json.text (Json.field params field))) ->
                Json.fail Conflict ("saved upload plan differs from context " ^ field)
              | Some _ | None -> ()));
          let plan = Transfer.Upload_plan.prepare ~fs ~params |> Disk.unwrap in
          let client =
            Client.connect ~sw ~env endpoint ~timeout_seconds:options.timeout_seconds
            |> Disk.unwrap
          in
          let result = Transfer.abort_upload plan ~client |> Disk.unwrap in
          output
            (if options.text
             then render_text result
             else Json.canonical (Protocol.response_json request (Success result)));
          0)
        else execute ~continuations:false endpoint options request
      | "request" :: rest ->
        let explicit_socket =
          Option.value_map (List.hd rest) ~default:false ~f:Filename.is_absolute
        in
        let endpoint, rest =
          match rest with
          | [] ->
            Json.fail
              Invalid_argument
              "request requires an action: --context ABS_FILE request get/list/...; or \
               request ABS_SOCKET METHOD"
          | _ :: _ when not explicit_socket ->
            let method_, tail =
              match Cli_reference.resolve_method ("request" :: rest) with
              | Ok method_ -> method_
              | Error _ -> Cli_reference.resolve_method rest |> Disk.unwrap
            in
            let endpoint, tail =
              match tail, default_endpoint with
              | socket :: _, _ when Filename.is_absolute socket -> with_endpoint tail
              | _, Some _ -> with_endpoint tail
              | _, None ->
                Json.fail
                  Invalid_argument
                  "supply --context ABS_FILE, --socket ABS_SOCKET, --ssh \
                   SSH_ALIAS/AUTHORITY or --url HTTPS_RPC_URL"
            in
            endpoint, method_ :: tail
          | _ -> with_endpoint rest
        in
        (match rest with
         | _ :: _ ->
           let method_, rest = Cli_reference.resolve_method rest |> Disk.unwrap in
           request endpoint method_ (parse_options ~fs ~stdin:(Eio.Stdenv.stdin env) rest)
         | [] ->
           Json.fail Invalid_argument "request requires METHOD: request ABS_SOCKET METHOD")
      | _ :: _ ->
        let method_, rest = Cli_reference.resolve_method arguments |> Disk.unwrap in
        let endpoint, rest = with_endpoint rest in
        request endpoint method_ (parse_options ~fs ~stdin:(Eio.Stdenv.stdin env) rest))
  in
  match result with
  | Ok code -> code
  | Error error ->
    (match !output_mode with
     | Json ->
       Protocol.error_response_json ~id:!response_id ~code:Application_failure error
       |> Json.canonical
       |> output
     | Text | Bytes -> diagnostic (Json.canonical (Problem.to_json error)));
    1
;;

let run ~env arguments = Eio.Switch.run (fun sw -> run_scoped ~sw ~env arguments)
