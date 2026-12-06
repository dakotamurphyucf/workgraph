open Core
open Planning_state

module Scope = struct
  type t =
    { include_archived : bool
    ; target : Entity_ref.t option
    ; project : Id.Project.t option
    ; includes : Entity_ref.t -> bool
    }
end

let search_scope_filter ?(indexed = false) t params =
  let include_archived =
    match Json.optional params "include_archived" with
    | None | Some `False -> false
    | Some `True -> true
    | Some _ -> Json.fail Invalid_argument "include_archived must be boolean"
  in
  let project =
    Option.map (Json.optional params "project_id") ~f:Id.Project.t_of_jsonaf
  in
  Option.iter project ~f:(fun id -> ignore (find_project t id : Project.t));
  let target =
    Option.map (Json.optional params "target") ~f:(fun json ->
      Api_codec.decode Evidence_wire.entity_ref json |> unwrap_domain)
  in
  Option.iter target ~f:(validate_target t);
  let all_visible =
    include_archived
    || (indexed
        && Planning_search_index.count t.search_index ~include_archived:true
           = Planning_search_index.count t.search_index ~include_archived:false)
  in
  let scope entity =
    (all_visible || search_visible t entity)
    && Option.for_all target ~f:(fun target ->
      Entity_ref.equal entity target
      ||
      match entity with
      | Resource id ->
        List.mem
          (Map.find_exn t.resources id).metadata.targets
          target
          ~equal:Entity_ref.equal
      | Workspace | Project _ | Milestone _ | Ticket _ -> false)
    && Option.for_all project ~f:(fun project ->
      match entity with
      | Resource id ->
        (Map.find_exn t.resources id).metadata.targets
        |> List.exists ~f:(fun target ->
          Option.equal Id.Project.equal (search_project t target) (Some project))
      | Workspace | Project _ | Milestone _ | Ticket _ ->
        Option.equal Id.Project.equal (search_project t entity) (Some project))
  in
  { Scope.include_archived; target; project; includes = scope }
;;

let search_scope t params = (search_scope_filter t params).includes

let scoped_targets t (scope : Scope.t) =
  Option.map scope.target ~f:(fun target ->
    let attached =
      Option.value_map (Map.find t.resources_by_target target) ~default:[] ~f:(fun ids ->
        Set.to_list ids |> List.map ~f:(fun id -> Entity_ref.Resource id))
    in
    List.filter (target :: attached) ~f:scope.includes)
;;

let search_kinds params =
  Option.map (Json.optional params "kinds") ~f:(fun value ->
    let kinds = Json.list value |> List.map ~f:Json.text in
    require
      ((not (List.is_empty kinds))
       && List.length kinds <= List.length Search.kinds
       && List.length kinds
          = List.length (List.dedup_and_sort kinds ~compare:String.compare)
       && List.for_all kinds ~f:(fun kind ->
         List.mem Search.kinds kind ~equal:String.equal))
      Invalid_argument
      "invalid search kinds";
    kinds)
;;

let searchable_text mime =
  let mime = String.lowercase mime in
  String.is_prefix mime ~prefix:"text/"
  || List.mem
       [ "application/json"; "application/xml"; "application/javascript" ]
       mime
       ~equal:String.equal
;;

let search_resources t ~params =
  Json.decode (fun () ->
    Json.fields
      params
      ~allowed:
        [ "workspace_id"
        ; "limit"
        ; "offset"
        ; "at_revision"
        ; "include_archived"
        ; "max_bytes"
        ; "text"
        ; "project_id"
        ; "target"
        ; "kinds"
        ; "count_mode"
        ; "freshness"
        ];
    Option.iter (Json.optional params "count_mode") ~f:(fun value ->
      Api_codec.decode Planning_context_api.Query.search_count_mode value
      |> unwrap_domain
      |> ignore);
    Option.iter (Json.optional params "freshness") ~f:(fun value ->
      Api_codec.decode Planning_context_api.Query.Search_freshness.codec value
      |> unwrap_domain
      |> ignore);
    ignore (Query_budget.of_params params : int);
    let text = Json.bounded_text (Json.field params "text") ~max_bytes:256 in
    require
      (not (String.is_empty (String.strip text)))
      Invalid_argument
      "search text cannot be empty";
    let limit =
      Option.value_map (Json.optional params "limit") ~default:50 ~f:Json.integer
    in
    require (limit > 0 && limit <= 100) Invalid_argument "limit must be 1..100";
    let offset =
      Option.value_map (Json.optional params "offset") ~default:0 ~f:Json.integer
    in
    Option.iter (Json.optional params "at_revision") ~f:(fun value ->
      expected t.revision (Json.integer value));
    require
      (offset = 0 || Option.is_some (Json.optional params "at_revision"))
      Invalid_argument
      "pagination requires at_revision";
    let scope = search_scope_filter t params in
    let kinds = search_kinds params in
    if
      not
        (Option.for_all kinds ~f:(fun kinds ->
           List.mem kinds "resource_text" ~equal:String.equal))
    then []
    else (
      let resources =
        match scoped_targets t scope with
        | Some targets ->
          List.filter_map targets ~f:(function
            | Entity_ref.Resource id -> Some (Map.find_exn t.resources id)
            | Workspace | Project _ | Milestone _ | Ticket _ -> None)
          |> List.sort ~compare:(fun a b -> Id.Resource.compare a.Resource.id b.id)
        | None ->
          Map.data t.resources
          |> List.filter ~f:(fun r -> scope.includes (Entity_ref.Resource r.Resource.id))
      in
      List.filter resources ~f:(fun r ->
        searchable_text (Resource.get_version r ~revision:None).mime_type)))
;;

let search_documents t ~params ~resource_texts ~text ~kinds ~count_mode =
  require
    (t.search_index_revision = t.revision)
    Conflict
    "planning metadata search index is awaiting reconciliation";
  let scope = search_scope_filter ~indexed:true t params in
  let targets = scoped_targets t scope in
  let include_archived = scope.include_archived in
  let sources_scanned =
    match targets, scope.project with
    | Some targets, _ ->
      List.sum
        (module Int)
        targets
        ~f:(fun target ->
          Planning_search_index.count_target t.search_index target ~include_archived)
    | None, None -> Planning_search_index.count t.search_index ~include_archived
    | None, Some project ->
      Map.fold
        t.resources
        ~init:
          (Planning_search_index.count_project t.search_index project ~include_archived)
        ~f:(fun ~key ~data:_ count ->
          let target = Entity_ref.Resource key in
          if scope.includes target
          then
            count
            + Planning_search_index.count_target t.search_index target ~include_archived
          else count)
  in
  let metadata =
    Planning_search_index.candidates
      t.search_index
      ~text
      ~kinds
      ~include_archived
      ~targets
      ~scope:scope.includes
      ~count_mode
  in
  let may_match = Search.Text.Capture.may_match resource_texts ~text in
  let resource_documents, resource_count =
    List.fold
      (Search.Text.Capture.texts resource_texts)
      ~init:([], 0)
      ~f:(fun (documents, count) extracted ->
        let resource =
          match Map.find t.resources extracted.Search.Text.id with
          | Some resource -> resource
          | None -> Json.fail Not_found "unknown extracted resource"
        in
        let target = Entity_ref.Resource resource.id in
        let current = Resource.get_version resource ~revision:None in
        require
          (scope.includes target && searchable_text current.mime_type)
          Invalid_argument
          "resource extraction is outside search scope";
        require
          (Int.equal current.revision extracted.version
           && String.equal current.digest extracted.digest)
          Conflict
          "stale resource text extraction";
        match extracted.outcome with
        | Invalid_utf8 -> documents, count
        | Content { text; total_bytes } ->
          require
            (String.length text <= 65_536 && total_bytes >= String.length text)
            Invalid_argument
            "invalid extracted text bounds";
          let documents =
            if may_match resource.id
            then
              { Search.Document.source = Resource_text resource.id
              ; target
              ; revision = current.revision
              ; fields = [ "text", text ]
              }
              :: documents
            else documents
          in
          documents, count + 1)
  in
  let compare left right =
    Search.Source.compare left.Search.Document.source right.Search.Document.source
  in
  let candidates =
    match resource_documents with
    | [] -> metadata
    | documents ->
      let resources = List.sort documents ~compare |> Sequence.of_list in
      Sequence.merge_sorted metadata resources ~compare
  in
  candidates, sources_scanned + resource_count
;;
