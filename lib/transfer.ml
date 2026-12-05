open Core

let digest value =
  let value = Json.text value in
  if
    String.length value <> 64
    || not
         (String.for_all value ~f:(fun c ->
            Char.is_digit c || Char.(c >= 'a' && c <= 'f')))
  then Json.fail Invalid_argument "invalid SHA-256 digest";
  value
;;

let invoke_result client method_ fields =
  let request =
    Protocol.Request.create ~id:"file-transfer" ~method_ ~params:(Json.obj fields)
    |> Disk.unwrap
  in
  Client.invoke client request |> Disk.unwrap
;;

let invoke client method_ fields =
  invoke_result client method_ fields
  |> Api_response.of_json
  |> Disk.unwrap
  |> Api_response.data
;;

(* File_content is also a durable-store reader. Only its client-owned source
   results are interpreted here; daemon responses never pass through this map. *)
let source_file_result ~operation ~path = function
  | Ok value -> value
  | Error error ->
    let kind =
      match error.Problem.kind with
      | Corrupt_store -> Problem.Invalid_argument
      | Storage_unavailable -> Local_io
      | ( Invalid_argument
        | Not_found
        | Conflict
        | Blocked
        | Dependency_cycle
        | Already_claimed
        | Stale_claim
        | Idempotency_conflict
        | Local_io
        | Outcome_unknown
        | Workspace_closed
        | Unsupported_version ) as kind -> kind
    in
    raise
      (Json.Decode_error
         (Problem.create kind (sprintf "%s %S: %s" operation path error.message)))
;;

module Upload_plan = struct
  type t =
    { workspace : Id.Workspace.t
    ; actor : Id.Actor.t
    ; run : Id.Run.t option
    ; ticket : Id.Ticket.t option
    ; mutation : Id.Mutation.t
    ; resource : Id.Resource.t
    ; expected_revision : int
    ; title : string
    ; filename : string
    ; mime_type : string
    ; file : string
    ; digest : string
    ; size_bytes : int
    ; upload : Id.Upload.t
    }

  let stable_upload ~actor ~mutation ~resource ~digest ~size_bytes =
    "u_"
    ^ Json.hash
        (Json.canonical
           (Json.obj
              [ "actor", Id.Actor.jsonaf_of_t actor
              ; "mutation", Id.Mutation.jsonaf_of_t mutation
              ; "resource", Id.Resource.jsonaf_of_t resource
              ; "digest", Json.string digest
              ; "size", Json.int size_bytes
              ]))
    |> Id.Upload.of_string
    |> Disk.unwrap
  ;;

  let upload_id t = t.upload

  let params t =
    Json.obj
      ([ "transfer_version", Current_format.value Upload_plan
       ; "upload_id", Id.Upload.jsonaf_of_t t.upload
       ; "workspace_id", Id.Workspace.jsonaf_of_t t.workspace
       ; "actor_id", Id.Actor.jsonaf_of_t t.actor
       ; "mutation_id", Id.Mutation.jsonaf_of_t t.mutation
       ; "resource_id", Id.Resource.jsonaf_of_t t.resource
       ; "expected_revision", Json.int t.expected_revision
       ; "title", Json.string t.title
       ; "filename", Json.string t.filename
       ; "mime_type", Json.string t.mime_type
       ; "file", Json.string t.file
       ; "digest", Json.string t.digest
       ; "size_bytes", Json.int t.size_bytes
       ]
       @ Option.to_list
           (Option.map t.run ~f:(fun run -> "run_id", Id.Run.jsonaf_of_t run))
       @ Option.to_list
           (Option.map t.ticket ~f:(fun ticket ->
              "ticket_id", Id.Ticket.jsonaf_of_t ticket)))
  ;;

  let finish_request t =
    Protocol.Request.create
      ~id:"file-transfer"
      ~method_:"resource.finish_upload"
      ~params:
        (Json.obj
           ([ "workspace_id", Id.Workspace.jsonaf_of_t t.workspace
            ; "actor_id", Id.Actor.jsonaf_of_t t.actor
            ; "mutation_id", Id.Mutation.jsonaf_of_t t.mutation
            ; "upload_id", Id.Upload.jsonaf_of_t t.upload
            ; "resource_id", Id.Resource.jsonaf_of_t t.resource
            ; "expected_revision", Json.int t.expected_revision
            ; "title", Json.string t.title
            ; "filename", Json.string t.filename
            ; "mime_type", Json.string t.mime_type
            ]
            @ Option.to_list
                (Option.map t.run ~f:(fun run -> "run_id", Id.Run.jsonaf_of_t run))))
    |> Disk.unwrap
  ;;

  let link_request t ~publication =
    let open Result.Let_syntax in
    let%bind () = Api_response.require_durable publication in
    Json.decode (fun () ->
      let data =
        Api_codec.decode Resource_wire.publication (Api_response.data publication)
        |> Disk.unwrap
      in
      let id = Id.Resource.t_of_jsonaf (Json.field data "resource_id") in
      let version =
        Api_codec.decode Resource_wire.version (Json.field data "version") |> Disk.unwrap
      in
      if
        not
          (Id.Resource.equal id t.resource
           && Int.equal
                (Json.integer (Json.field data "revision"))
                (t.expected_revision + 1)
           && String.equal version.digest t.digest
           && Option.equal Int.equal version.size_bytes (Some t.size_bytes)
           && Id.Actor.equal version.actor t.actor
           && String.equal version.filename t.filename
           && String.equal version.mime_type t.mime_type)
      then Json.fail Conflict "finish publication differs from the saved upload plan";
      match t.ticket with
      | None -> None
      | Some ticket ->
        let link_mutation =
          "link_"
          ^ Json.hash
              (Json.canonical
                 (Json.obj
                    [ "mutation_id", Id.Mutation.jsonaf_of_t t.mutation
                    ; "resource_id", Id.Resource.jsonaf_of_t t.resource
                    ; "ticket_id", Id.Ticket.jsonaf_of_t ticket
                    ]))
        in
        let params =
          Json.obj
            ([ "workspace_id", Id.Workspace.jsonaf_of_t t.workspace
             ; "actor_id", Id.Actor.jsonaf_of_t t.actor
             ; "mutation_id", Json.string link_mutation
             ; "resource_id", Id.Resource.jsonaf_of_t t.resource
             ; "expected_revision", Json.field (Api_response.data publication) "revision"
             ; "target", Entity_ref.jsonaf_of_t (Ticket ticket)
             ]
             @ Option.to_list
                 (Option.map t.run ~f:(fun run -> "run_id", Id.Run.jsonaf_of_t run)))
        in
        let request =
          Protocol.Request.create
            ~id:"upload-ticket-link"
            ~method_:"resource.link"
            ~params
          |> Disk.unwrap
        in
        Some request)
  ;;

  let prepare ~fs ~params =
    Disk.protect (fun () ->
      if Option.is_some (Json.optional params "transfer_version")
      then Current_format.validate Upload_plan params |> Disk.unwrap;
      Json.fields
        params
        ~allowed:
          [ "transfer_version"
          ; "upload_id"
          ; "workspace_id"
          ; "actor_id"
          ; "run_id"
          ; "ticket_id"
          ; "mutation_id"
          ; "resource_id"
          ; "expected_revision"
          ; "title"
          ; "filename"
          ; "mime_type"
          ; "file"
          ; "digest"
          ; "size_bytes"
          ];
      let get key = Json.field params key in
      let workspace = Id.Workspace.t_of_jsonaf (get "workspace_id") in
      let actor = Id.Actor.t_of_jsonaf (get "actor_id") in
      let run = Option.map (Json.optional params "run_id") ~f:Id.Run.t_of_jsonaf in
      let ticket =
        Option.map (Json.optional params "ticket_id") ~f:Id.Ticket.t_of_jsonaf
      in
      let mutation = Id.Mutation.t_of_jsonaf (get "mutation_id") in
      let resource = Id.Resource.t_of_jsonaf (get "resource_id") in
      let expected_revision = Json.integer (get "expected_revision") in
      let title = Json.text (get "title") in
      let file = Json.text (get "file") in
      Disk.absolute file;
      let filename =
        Option.value_map
          (Json.optional params "filename")
          ~default:(Filename.basename file)
          ~f:Json.text
      in
      let mime_type =
        Option.value_map
          (Json.optional params "mime_type")
          ~default:"application/octet-stream"
          ~f:Json.text
      in
      Resource.validate_metadata
        { title; filename; mime_type; description = ""; targets = []; archived = false };
      let digest, size_bytes =
        match
          ( Json.optional params "transfer_version"
          , Json.optional params "digest"
          , Json.optional params "size_bytes" )
        with
        | None, None, None ->
          Blob.inspect Eio.Path.(fs / file)
          |> source_file_result ~operation:"inspect upload source" ~path:file
        | Some _, Some hash, Some size -> digest hash, Json.integer size
        | _ ->
          Json.fail
            Invalid_argument
            "upload plan requires version, digest and size together"
      in
      if size_bytes > Resource.max_blob_bytes
      then Json.fail Invalid_argument "upload exceeds 512MiB";
      let upload = stable_upload ~actor ~mutation ~resource ~digest ~size_bytes in
      (match
         Json.optional params "transfer_version", Json.optional params "upload_id"
       with
       | Some _, Some supplied
         when Id.Upload.equal upload (Id.Upload.t_of_jsonaf supplied) -> ()
       | None, None -> ()
       | _ -> Json.fail Invalid_argument "saved upload_id differs from the plan identity");
      { workspace
      ; actor
      ; run
      ; ticket
      ; mutation
      ; resource
      ; expected_revision
      ; title
      ; filename
      ; mime_type
      ; file
      ; digest
      ; size_bytes
      ; upload
      })
  ;;
end

let upload_publication (plan : Upload_plan.t) ~client ~fs =
  Disk.protect (fun () ->
    let identity =
      [ "workspace_id", Id.Workspace.jsonaf_of_t plan.workspace
      ; "actor_id", Id.Actor.jsonaf_of_t plan.actor
      ]
    in
    let upload_id = Id.Upload.to_string (Upload_plan.upload_id plan) in
    let finish = Upload_plan.finish_request plan in
    let receipt =
      invoke
        client
        "workspace.receipt"
        (identity @ [ "mutation_id", Id.Mutation.jsonaf_of_t plan.mutation ])
    in
    (match Json.text (Json.field receipt "status") with
     | "committed" -> ()
     | "absent" ->
       let actual, size =
         Blob.inspect Eio.Path.(fs / plan.file)
         |> source_file_result ~operation:"inspect upload source" ~path:plan.file
       in
       if not (String.equal actual plan.digest && Int.equal size plan.size_bytes)
       then Json.fail Conflict "source file differs from saved upload plan";
       let scope = identity @ [ "upload_id", Json.string upload_id ] in
       let begun =
         invoke
           client
           "upload.begin"
           (scope
            @ [ "digest", Json.string plan.digest
              ; "size_bytes", Json.int plan.size_bytes
              ])
       in
       let check_received response expected =
         if
           not
             (String.equal (Json.text (Json.field response "upload_id")) upload_id
              && String.equal (digest (Json.field response "digest")) plan.digest
              && Int.equal
                   (Json.integer (Json.field response "size_bytes"))
                   plan.size_bytes)
         then Json.fail Conflict "upload acknowledgement identity differs";
         let received = Json.integer (Json.field response "received") in
         if
           received > plan.size_bytes
           || Option.exists expected ~f:(fun n -> not (Int.equal n received))
         then Json.fail Conflict "upload acknowledgement offset differs";
         received
       in
       let offset = check_received begun None in
       let rec chunks offset =
         if offset < plan.size_bytes
         then (
           let bytes, size =
             Blob.read_range
               Eio.Path.(fs / plan.file)
               ~offset
               ~length:Upload.max_chunk_bytes
             |> source_file_result ~operation:"read upload source" ~path:plan.file
           in
           if (not (Int.equal size plan.size_bytes)) || String.is_empty bytes
           then Json.fail Conflict "source changed during upload";
           let next = offset + String.length bytes in
           let response =
             invoke
               client
               "upload.chunk"
               (scope
                @ [ "offset", Json.int offset
                  ; "data_base64", Json.string (Base64.encode_string bytes)
                  ])
           in
           ignore (check_received response (Some next) : int);
           chunks next)
       in
       chunks offset
     | _ -> Json.fail Invalid_argument "invalid workspace receipt status");
    let response = Client.invoke client finish |> Disk.unwrap in
    let decoded = Api_response.of_json response |> Disk.unwrap in
    Api_response.require_durable decoded |> Disk.unwrap;
    response)
;;

let abort_upload (plan : Upload_plan.t) ~client =
  Disk.protect (fun () ->
    invoke_result
      client
      "upload.abort"
      [ "workspace_id", Id.Workspace.jsonaf_of_t plan.workspace
      ; "actor_id", Id.Actor.jsonaf_of_t plan.actor
      ; "upload_id", Id.Upload.jsonaf_of_t (Upload_plan.upload_id plan)
      ])
;;

module Upload_result = struct
  type t =
    | Complete of Jsonaf.t
    | Link_failed of
        { publication : Jsonaf.t
        ; error : Problem.t
        }

  let envelope t ~request ~saved_request =
    match t with
    | Complete receipt -> receipt
    | Link_failed { publication; error } ->
      Json.obj
        [ ( "data"
          , Json.obj
              [ "publication_status", Json.string "committed"
              ; "publication", publication
              ; "ticket_link_status", Json.string "failed"
              ; "ticket_link_error", Problem.to_json error
              ; "atomic", `False
              ; "retry_request", Protocol.Request.to_json request
              ; ( "saved_request"
                , match saved_request with
                  | Some path -> Json.string path
                  | None -> `Null )
              ] )
        ; "meta", Json.obj []
        ]
  ;;
end

let upload_with_link (plan : Upload_plan.t) ~client ~fs =
  let open Result.Let_syntax in
  let%bind publication = upload_publication plan ~client ~fs in
  let%bind result = Api_response.of_json publication in
  let%bind request = Upload_plan.link_request plan ~publication:result in
  match request with
  | None -> Ok (Upload_result.Complete publication)
  | Some request ->
    let link =
      Result.bind (Client.invoke client request) ~f:(fun response ->
        match
          Json.decode (fun () ->
            let envelope = Api_response.of_json response |> Disk.unwrap in
            Api_response.require_durable envelope |> Disk.unwrap;
            (match Api_catalog.find "resource.link" with
             | Some (Api_method.Packed.Pack definition) ->
               Api_codec.decode
                 (Api_method.response_codec definition)
                 (Api_response.data envelope)
               |> Disk.unwrap
               |> ignore
             | None -> assert false);
            response)
        with
        | Ok receipt -> Ok receipt
        | Error error ->
          Error
            (Problem.create
               Outcome_unknown
               ("invalid ticket link acknowledgement: " ^ error.message)))
    in
    (match link with
     | Error error -> Ok (Upload_result.Link_failed { publication; error })
     | Ok ticket_link ->
       let data =
         match Api_response.data result with
         | `Object fields ->
           Json.obj (fields @ [ "ticket_link", ticket_link; "atomic", `False ])
         | _ -> assert false
       in
       Ok (Complete (Json.obj [ "data", data; "meta", Api_response.meta result ])))
;;

let upload plan ~client ~fs =
  Result.bind (upload_with_link plan ~client ~fs) ~f:(function
    | Upload_result.Complete receipt -> Ok receipt
    | Link_failed { publication; error } ->
      Error
        { error with
          message =
            "publication committed; ticket link failed; retry the same saved upload \
             plan. Publication receipt: "
            ^ Json.canonical publication
            ^ "; link error: "
            ^ error.message
        })
;;

module Download = struct
  type t =
    { workspace : Id.Workspace.t
    ; resource : Id.Resource.t
    ; version : int option
    ; destination : string
    ; spool : string option
    }

  let of_params params =
    Json.decode (fun () ->
      Json.fields
        params
        ~allowed:[ "workspace_id"; "resource_id"; "version"; "destination"; "spool" ];
      let workspace = Id.Workspace.t_of_jsonaf (Json.field params "workspace_id") in
      let resource = Id.Resource.t_of_jsonaf (Json.field params "resource_id") in
      let version = Option.map (Json.optional params "version") ~f:Json.integer in
      if Option.exists version ~f:(Int.equal 0)
      then Json.fail Invalid_argument "resource version must be positive";
      let destination = Json.text (Json.field params "destination") in
      let spool = Option.map (Json.optional params "spool") ~f:Json.text in
      if String.equal destination "-"
      then Option.iter spool ~f:Disk.absolute
      else (
        Disk.absolute destination;
        if Option.is_some spool
        then Json.fail Invalid_argument "spool requires destination -");
      { workspace; resource; version; destination; spool })
  ;;
end

let copy_download (plan : Download.t) ~client ~output =
  let rec chunks offset selected_version expected_digest expected_size context =
    let params =
      [ "workspace_id", Id.Workspace.jsonaf_of_t plan.workspace
      ; "resource_id", Id.Resource.jsonaf_of_t plan.resource
      ; "offset", Json.int offset
      ; "length", Json.int Upload.max_chunk_bytes
      ]
      @ Option.value_map selected_version ~default:[] ~f:(fun version ->
        [ "version", Json.int version ])
    in
    let result = invoke client "resource.read_chunk" params in
    let version = Json.integer (Json.field result "version") in
    let hash = digest (Json.field result "digest") in
    let size = Json.integer (Json.field result "size_bytes") in
    if
      version = 0
      || size > Resource.max_blob_bytes
      || (not
            (Id.Resource.equal
               (Id.Resource.t_of_jsonaf (Json.field result "resource_id"))
               plan.resource))
      || Json.integer (Json.field result "offset") <> offset
      || Option.exists selected_version ~f:(fun previous ->
        not (Int.equal previous version))
      || Option.exists expected_digest ~f:(fun previous ->
        not (String.equal previous hash))
      || Option.exists expected_size ~f:(fun previous -> not (Int.equal previous size))
    then Json.fail Conflict "download version or range identity changed";
    let encoded =
      Json.bounded_text
        (Json.field result "data_base64")
        ~max_bytes:((Upload.max_chunk_bytes + 2) / 3 * 4)
    in
    let bytes =
      match Base64.decode encoded with
      | Ok bytes when String.equal (Base64.encode_string bytes) encoded -> bytes
      | Ok _ | Error _ -> Json.fail Corrupt_store "invalid base64 download chunk"
    in
    let length = String.length bytes in
    if
      offset > size
      || length > Upload.max_chunk_bytes
      || length <> Int.min Upload.max_chunk_bytes (size - offset)
      || not (String.equal (Json.hash bytes) (digest (Json.field result "chunk_digest")))
    then Json.fail Corrupt_store "download chunk length or checksum differs";
    let next = offset + length in
    let eof =
      match Json.field result "eof" with
      | `True -> true
      | `False -> false
      | _ -> Json.fail Corrupt_store "invalid download EOF"
    in
    if not (Bool.equal eof (Int.equal next size))
    then Json.fail Corrupt_store "inconsistent download EOF";
    (match Json.field result "next_offset" with
     | `Null when eof -> ()
     | value when (not eof) && Json.integer value = next -> ()
     | _ -> Json.fail Corrupt_store "inconsistent download cursor");
    Eio.Flow.copy_string bytes output;
    let context = Digestif.SHA256.feed_string context bytes in
    if eof
    then (
      if not (String.equal Digestif.SHA256.(get context |> to_hex) hash)
      then Json.fail Corrupt_store "complete download checksum differs";
      Json.obj
        [ "resource_id", Id.Resource.jsonaf_of_t plan.resource
        ; "version", Json.int version
        ; "digest", Json.string hash
        ; "size_bytes", Json.int size
        ; "destination", Json.string plan.destination
        ])
    else chunks next (Some version) (Some hash) (Some size) context
  in
  chunks 0 plan.version None None Digestif.SHA256.empty
;;

let stream (plan : Download.t) ~client ~output =
  Disk.protect (fun () ->
    if not (String.equal plan.destination "-" && Option.is_none plan.spool)
    then Json.fail Invalid_argument "stream requires destination - without spool";
    copy_download plan ~client ~output)
;;

let download (plan : Download.t) ~client ~fs ~random =
  Local_file.protect ~operation:"download destination" ~path:plan.destination (fun () ->
    Disk.absolute plan.destination;
    if Option.is_some plan.spool
    then Json.fail Invalid_argument "file download cannot specify spool";
    let dst = Eio.Path.(fs / plan.destination) in
    (match Eio.Path.kind ~follow:false dst with
     | `Not_found -> ()
     | _ ->
       Json.fail
         Invalid_argument
         (sprintf "download destination %S already exists" plan.destination));
    let random_bytes = Cstruct.create 32 in
    Eio.Flow.read_exact random random_bytes;
    let temporary =
      Eio.Path.(
        fs
        / (plan.destination ^ ".downloading-" ^ Json.hash (Cstruct.to_string random_bytes)))
    in
    let owned = ref false in
    let cleanup () =
      if !owned
      then
        Eio.Cancel.protect (fun () ->
          ignore
            (Disk.protect (fun () -> Eio.Path.unlink temporary)
             : (unit, Problem.t) Result.t))
    in
    Fun.protect ~finally:cleanup (fun () ->
      let response =
        Eio.Path.with_open_out ~create:(`Exclusive 0o600) temporary (fun output ->
          owned := true;
          let receipt = copy_download plan ~client ~output in
          Eio.File.sync output;
          receipt)
      in
      Local_file.link_exclusive
        ~src:temporary
        ~dst
        ~operation:"publish download destination";
      (match Eio.Path.split dst with
       | None -> assert false
       | Some (parent, _) ->
         (match Disk.protect (fun () -> Platform.sync_directory parent) with
          | Ok () -> ()
          | Error error ->
            Json.fail
              Outcome_unknown
              ("download installed but directory sync failed: " ^ error.message)));
      response))
;;
