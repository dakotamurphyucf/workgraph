open Core
open Workgraph
module Wire = Planning_context_wire.Search

let unwrap = function
  | Ok value -> value
  | Error problem -> failwith problem.Problem.message
;;

let document source target revision fields : Search.Document.t =
  { source; target; revision; fields }
;;

let wire_item (item : Search.Item.t) : Wire.Item.t =
  let source : Wire.Source.t =
    match item.source with
    | Workspace id -> Workspace id
    | Project id -> Project id
    | Milestone id -> Milestone id
    | Ticket id -> Ticket id
    | Comment id -> Comment id
    | Handoff id -> Handoff id
    | Resource id -> Resource id
    | Resource_text id -> Resource_text id
    | Fact { scope = Ticket id; key } ->
      Fact { scope = Ticket id; key = Facts.Key.of_string key |> unwrap }
    | Fact _ -> failwith "unexpected fixture scope"
  in
  { source = { source; revision = item.revision }
  ; target = item.target
  ; matches =
      List.map item.matches ~f:(fun (hit : Search.Match.t) ->
        { Wire.Match.field = hit.field
        ; match_offset = hit.match_offset
        ; match_bytes = hit.match_bytes
        ; snippet_offset = hit.snippet_offset
        ; snippet = hit.snippet
        })
  }
;;

let assert_query
      state
      documents
      ~params
      ?(resource_texts = [])
      ?kinds
      ?(bounded = false)
      ?(offset = 0)
      ?(limit = 50)
      text
  =
  let params =
    Json.obj
      ([ "text", Json.string text
       ; "offset", Json.int offset
       ; "limit", Json.int limit
       ; "at_revision", Json.int (State.revision state)
       ]
       @ params
       @ (if bounded then [ "count_mode", Json.string "bounded" ] else [])
       @ Option.to_list
           (Option.map kinds ~f:(fun kinds ->
              "kinds", `Array (List.map kinds ~f:Json.string))))
  in
  let data =
    State.query_with_texts state ~resource_texts ~method_:"search.query" ~params
    |> unwrap
    |> fun result -> Json.field result "data"
  in
  let expected = Search.typed_matches documents ~text ~kinds ~offset ~limit in
  let items =
    List.map expected.items ~f:(fun item ->
      Api_codec.encode Wire.Item.codec (wire_item item) |> unwrap)
  in
  let remaining = Int.max 0 (expected.total - offset - List.length items) in
  let next_offset =
    if remaining > 0 then Json.int (offset + List.length items) else `Null
  in
  let actual field = Json.canonical (Json.field data field) in
  let expect field value =
    [%test_result: string]
      (actual field)
      ~expect:(Json.canonical value)
      ~message:(sprintf "%s, %s" field (Json.canonical params))
  in
  expect "items" (`Array items);
  expect "remaining" (if bounded && remaining > 0 then `Null else Json.int remaining);
  if bounded then expect "has_more" (if remaining > 0 then `True else `False);
  expect "next_offset" next_offset;
  expect "sources_scanned" (Json.int (List.length documents));
  expect "index_revision" (Json.int (State.revision state))
;;

let%expect_test
    "planning postings agree with full substring scans across replay and edits"
  =
  let workspace = Id.Workspace.of_string "native" |> unwrap in
  let project = Id.Project.of_string "p" |> unwrap in
  let other_project = Id.Project.of_string "q" |> unwrap in
  let milestone = Id.Milestone.of_string "m" |> unwrap in
  let ticket = Id.Ticket.of_string "a" |> unwrap in
  let other_ticket = Id.Ticket.of_string "b" |> unwrap in
  let comment = Id.Comment.of_string "note" |> unwrap in
  let duplicate_comment = Id.Comment.of_string "same" |> unwrap in
  let fallback_comment = Id.Comment.of_string "fallback" |> unwrap in
  let resource = Id.Resource.of_string "r" |> unwrap in
  let actor = Id.Actor.of_string "owner" |> unwrap in
  let empty () = State.empty ~workspace ~name:"Original" |> unwrap in
  let state = ref (empty ()) in
  let events = ref [] in
  let apply_json method_ params =
    let command = Domain_command.decode ~method_ ~params |> unwrap in
    let prepared = State.prepare !state command ~actor ~timestamp:"now" |> unwrap in
    events := State.events prepared :: !events;
    state := State.candidate prepared
  in
  let apply method_ params = apply_json method_ (Jsonaf.of_string params) in
  let ticket_target = Entity_ref.Ticket ticket in
  let resource_target = Entity_ref.Resource resource in
  assert_query
    !state
    [ document (Workspace workspace) Workspace 0 [ "name", "Original" ] ]
    ~params:[]
    "RIG";
  apply "workspace.update" {|{"expected_revision":"0","name":"Needle room"}|};
  apply
    "project.create"
    {|{"project_id":"p","title":"Needle Plan abc","description":"bcdy"}|};
  apply "project.create" {|{"project_id":"q","title":"Other Project"}|};
  apply
    "milestone.create"
    {|{"milestone_id":"m","project_id":"p","title":"Needle Milestone"}|};
  apply
    "ticket.create"
    {|{"ticket_id":"a","project_id":"p","milestone_id":"m","title":"Needle ticket","description":"éλ Needle nEE dle"}|};
  apply "ticket.create" {|{"ticket_id":"b","project_id":"q","title":"Other ticket"}|};
  apply
    "comment.add"
    {|{"comment_id":"note","target":{"kind":"ticket","id":"a"},"body":"Needle comment"}|};
  apply
    "comment.add"
    {|{"comment_id":"same","target":{"kind":"ticket","id":"a"},"body":"Needle comment"}|};
  let random = Stdlib.Random.State.make [| 51 |] in
  let uncommon =
    String.init 15000 ~f:(fun _ ->
      Char.of_int_exn (33 + Stdlib.Random.State.int random 94))
  in
  let fallback_body = "only-fallback-phrase " ^ uncommon in
  apply_json
    "comment.add"
    (Json.obj
       [ "comment_id", Json.string "fallback"
       ; "target", Entity_ref.jsonaf_of_t ticket_target
       ; "body", Json.string fallback_body
       ]);
  apply
    "handoff.set"
    {|{"ticket_id":"a","expected_revision":"0","summary":"Needle handoff","next_steps":"Next","evidence":"Evidence"}|};
  apply
    "fact.put"
    {|{"scope":{"kind":"ticket","id":"a"},"expected_revision":"0","key":"Needle fact","value":{"a":"éλ data"}}|};
  apply
    "resource.put_text"
    {|{"resource_id":"r","expected_revision":"0","title":"Needle resource","text":"Needle content"}|};
  apply
    "resource.link"
    {|{"resource_id":"r","expected_revision":"1","target":{"kind":"ticket","id":"a"}}|};
  let source_workspace revision =
    document (Workspace workspace) Workspace revision [ "name", "Needle room" ]
  in
  let source_project revision =
    document
      (Project project)
      (Project project)
      revision
      [ "title", "Needle Plan abc"; "description", "bcdy" ]
  in
  let source_other_project =
    document
      (Project other_project)
      (Project other_project)
      1
      [ "title", "Other Project" ]
  in
  let source_milestone revision =
    document
      (Milestone milestone)
      (Milestone milestone)
      revision
      [ "title", "Needle Milestone" ]
  in
  let source_ticket revision =
    document
      (Ticket ticket)
      ticket_target
      revision
      [ "title", "Needle ticket"; "description", "éλ Needle nEE dle" ]
  in
  let source_other_ticket =
    document (Ticket other_ticket) (Ticket other_ticket) 1 [ "title", "Other ticket" ]
  in
  let source_comment revision body =
    document (Comment comment) ticket_target revision [ "body", body ]
  in
  let source_duplicate =
    document (Comment duplicate_comment) ticket_target 1 [ "body", "Needle comment" ]
  in
  let source_fallback =
    document (Comment fallback_comment) ticket_target 1 [ "body", fallback_body ]
  in
  let source_handoff =
    document
      (Handoff ticket)
      ticket_target
      1
      [ "summary", "Needle handoff"; "next_steps", "Next"; "evidence", "Evidence" ]
  in
  let source_fact =
    document
      (Fact { scope = ticket_target; key = "Needle fact" })
      ticket_target
      1
      [ "key", "Needle fact"; "value", {|{"a":"éλ data"}|} ]
  in
  let source_resource revision =
    document
      (Resource resource)
      resource_target
      revision
      [ "title", "Needle resource"; "filename", "r.txt" ]
  in
  let resource_texts =
    let version = State.resource_version !state resource ~revision:None |> unwrap in
    [ { Search.Text.id = resource
      ; version = version.revision
      ; digest = version.digest
      ; outcome = Content { text = "Needle content"; total_bytes = 14 }
      }
    ]
  in
  let source_resource_text =
    document (Resource_text resource) resource_target 1 [ "text", "Needle content" ]
  in
  let retained = !state in
  let ticket_sources =
    [ source_ticket 1
    ; source_comment 1 "Needle comment"
    ; source_duplicate
    ; source_fallback
    ; source_handoff
    ; source_fact
    ]
  in
  let retained_sources =
    [ source_other_project
    ; source_workspace 1
    ; source_resource_text
    ; source_project 1
    ; source_milestone 1
    ; source_other_ticket
    ; source_resource 2
    ]
    @ ticket_sources
  in
  List.iter
    [ "nEeDlE"; "a"; "é"; "éλ"; "abcd"; "only-fallback-phrase"; "aaaaaaa"; "nohit-6z9x" ]
    ~f:(assert_query retained retained_sources ~params:[] ~resource_texts);
  assert_query
    retained
    retained_sources
    ~params:[]
    ~resource_texts
    ~limit:2
    ~offset:2
    "needle";
  let retained_metadata =
    List.filter retained_sources ~f:(fun document ->
      not
        (String.equal
           (Search.Source.kind document.Search.Document.source)
           "resource_text"))
  in
  assert_query retained retained_metadata ~params:[] ~kinds:[ "fact"; "comment" ] "needle";
  assert_query
    retained
    retained_metadata
    ~params:[]
    ~kinds:[ "comment" ]
    ~bounded:true
    ~limit:1
    "needle";
  let target_params =
    [ "target", Jsonaf.of_string {|{"kind":"ticket","ticket_id":"a"}|} ]
  in
  assert_query
    retained
    (source_resource 2 :: source_resource_text :: ticket_sources)
    ~params:target_params
    ~resource_texts
    "needle";
  let project_params id = [ "project_id", Id.Project.jsonaf_of_t id ] in
  assert_query
    retained
    ([ source_project 1; source_milestone 1; source_resource 2; source_resource_text ]
     @ ticket_sources)
    ~params:(project_params project)
    ~resource_texts
    "needle";
  apply
    "comment.edit"
    {|{"comment_id":"note","expected_revision":"1","body":"Replaced body"}|};
  assert_query
    !state
    [ source_ticket 1
    ; source_comment 2 "Replaced body"
    ; source_duplicate
    ; source_fallback
    ; source_handoff
    ; source_fact
    ; source_resource 2
    ]
    ~params:target_params
    "replaced";
  apply "comment.tombstone" {|{"comment_id":"note","expected_revision":"2"}|};
  apply
    "fact.delete"
    {|{"scope":{"kind":"ticket","id":"a"},"expected_revision":"1","key":"Needle fact"}|};
  apply
    "milestone.archive"
    {|{"milestone_id":"m","expected_revision":"1","archived":true}|};
  assert_query
    !state
    [ source_project 1; source_resource 2 ]
    ~params:(project_params project)
    "needle";
  assert_query !state [ source_resource 2 ] ~params:target_params "needle";
  apply
    "ticket.move"
    {|{"ticket_id":"a","expected_revision":"1","project_id":"q","parent_ticket_id":null,"milestone_id":null}|};
  assert_query
    !state
    [ source_other_project
    ; source_ticket 2
    ; source_other_ticket
    ; source_duplicate
    ; source_handoff
    ; source_fallback
    ; source_resource 2
    ]
    ~params:(project_params other_project)
    "needle";
  apply "project.archive" {|{"project_id":"q","expected_revision":"1","archived":true}|};
  assert_query
    !state
    [ source_resource 2 ]
    ~params:(project_params other_project)
    "needle";
  apply "resource.archive" {|{"resource_id":"r","expected_revision":"2","archived":true}|};
  apply "workspace.archive" {|{"expected_revision":"1","archived":true}|};
  let archived_docs =
    [ source_workspace 2
    ; source_project 1
    ; source_milestone 2
    ; source_ticket 2
    ; document
        (Project other_project)
        (Project other_project)
        2
        [ "title", "Other Project" ]
    ; source_other_ticket
    ; source_duplicate
    ; source_handoff
    ; source_fallback
    ; source_resource 3
    ]
  in
  assert_query !state [ source_workspace 2; source_project 1 ] ~params:[] "needle";
  let all = [ "include_archived", `True ] in
  assert_query !state archived_docs ~params:all "needle";
  let replayed =
    List.fold (List.rev !events) ~init:(empty ()) ~f:(fun previous event ->
      State.replay previous event |> unwrap)
  in
  assert_query replayed archived_docs ~params:all "needle";
  assert_query replayed [ source_workspace 2; source_project 1 ] ~params:[] "needle";
  assert_query retained retained_sources ~params:[] ~resource_texts "needle";
  let chronological = List.rev !events in
  let replay_raw events =
    List.fold events ~init:(empty ()) ~f:(fun previous event ->
      State.replay ~defer_search_index:true previous event |> unwrap)
  in
  let raw_retained = replay_raw (List.take chronological (State.revision retained)) in
  let raw_resources =
    State.search_resources
      raw_retained
      ~params:(Json.obj (("text", Json.string "needle") :: target_params))
    |> unwrap
  in
  [%test_result: string list]
    (List.map raw_resources ~f:(fun resource ->
       Id.Resource.to_string resource.Resource.id))
    ~expect:[ "r" ];
  let unsynchronized =
    State.query
      raw_retained
      ~method_:"search.query"
      ~params:(Json.obj [ "text", Json.string "needle" ])
  in
  assert (Result.is_error unsynchronized);
  let indexed_retained =
    State.index_search_since ~previous:(State.search_index_base raw_retained) raw_retained
  in
  assert_query indexed_retained retained_sources ~params:[] ~resource_texts "needle";
  let raw = replay_raw chronological in
  let indexed = State.index_search_since ~previous:indexed_retained raw in
  assert_query indexed archived_docs ~params:all "needle";
  assert_query indexed [ source_workspace 2; source_project 1 ] ~params:[] "needle";
  let command =
    Domain_command.decode
      ~method_:"workspace.archive"
      ~params:(Jsonaf.of_string {|{"expected_revision":"2","archived":false}|})
    |> unwrap
  in
  let after =
    match
      State.prepare_submission
        raw
        ~defer_search_index:true
        command
        ~actor
        ~timestamp:"now"
      |> unwrap
    with
    | State.Submission.Prepared prepared -> State.candidate prepared
    | State.Submission.Observed _ -> failwith "expected a prepared workspace update"
  in
  let indexed_after = State.index_search_since ~previous:indexed after in
  assert_query indexed_after [ source_workspace 3; source_project 1 ] ~params:[] "needle";
  print_endline "indexed and full-scan results agree";
  [%expect {| indexed and full-scan results agree |}]
;;
