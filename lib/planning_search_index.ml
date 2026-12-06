open Core

module Source = struct
  module T = struct
    include Search.Source
  end

  include T
  include Comparable.Make (T)
end

module Content = struct
  module T = struct
    type t = string list [@@deriving compare, sexp]
  end

  include T
  include Comparable.Make (T)

  let of_document (document : Search.Document.t) = List.map document.fields ~f:snd
end

module Entry = struct
  type t =
    { document : Search.Document.t
    ; content : Content.t
    }
end

module Group = struct
  type t =
    { content : Content.t
    ; sources : Source.Set.t
    ; grams : int array option
    }
end

module Target = struct
  type t =
    { sources : Source.Set.t
    ; visible : bool
    ; project : Id.Project.t option
    }

  let empty = { sources = Source.Set.empty; visible = true; project = None }
end

module Count = struct
  type t =
    { visible : int
    ; total : int
    }

  let empty = { visible = 0; total = 0 }
end

type t =
  { entries : Entry.t Source.Map.t
  ; groups : Group.t Content.Map.t
  ; postings : Content.Set.t Int.Map.t
  ; fallback : Content.Set.t
  ; gram_count : int
  ; by_target : (Entity_ref.t, Target.t, Entity_ref.comparator_witness) Map.t
  ; by_project : Count.t Id.Project.Map.t
  ; visible_count : int
  }

let empty =
  { entries = Source.Map.empty
  ; groups = Content.Map.empty
  ; postings = Int.Map.empty
  ; fallback = Content.Set.empty
  ; gram_count = 0
  ; by_target = Map.empty (module Entity_ref)
  ; by_project = Id.Project.Map.empty
  ; visible_count = 0
  }
;;

let iter_grams text ~f =
  let byte i = Char.to_int (Char.lowercase text.[i]) in
  let length = String.length text in
  let rec loop i previous =
    if i < length
    then (
      let gram = (previous lsl 8) lor byte i in
      f gram;
      loop (i + 1) (gram land 0xffff))
  in
  if length >= 3 then loop 2 ((byte 0 lsl 8) lor byte 1)
;;

let group_grams fields ~maximum =
  let grams = Int.Hash_set.create () in
  with_return (fun return ->
    List.iter fields ~f:(fun text ->
      iter_grams text ~f:(fun gram ->
        Hash_set.add grams gram;
        if Hash_set.length grams > maximum then return.return None));
    Some (Hash_set.to_array grams))
;;

let change_target t target ~f =
  let prev = Map.find t.by_target target |> Option.value ~default:Target.empty in
  let next : Target.t = f prev in
  let visible group = if group.Target.visible then Set.length group.sources else 0 in
  let by_project =
    let change index project ~total ~visible =
      if total = 0 && visible = 0
      then index
      else
        Map.change index project ~f:(fun old ->
          let old = Option.value old ~default:Count.empty in
          let total = old.total + total in
          Option.some_if (total > 0) { Count.visible = old.visible + visible; total })
    in
    match prev.project, next.project with
    | Some before, Some after when Id.Project.equal before after ->
      change
        t.by_project
        after
        ~total:(Set.length next.sources - Set.length prev.sources)
        ~visible:(visible next - visible prev)
    | before, after ->
      let index =
        Option.value_map before ~default:t.by_project ~f:(fun project ->
          change
            t.by_project
            project
            ~total:(-Set.length prev.sources)
            ~visible:(-visible prev))
      in
      Option.value_map after ~default:index ~f:(fun project ->
        change index project ~total:(Set.length next.sources) ~visible:(visible next))
  in
  { t with
    by_target =
      Map.change t.by_target target ~f:(fun _ ->
        Option.some_if (not (Set.is_empty next.sources)) next)
  ; by_project
  ; visible_count = t.visible_count + visible next - visible prev
  }
;;

let set_scope t target ~visible ~project =
  match Map.find t.by_target target with
  | Some group
    when (not (Bool.equal group.visible visible))
         || not (Option.equal Id.Project.equal group.project project) ->
    change_target t target ~f:(fun group -> { group with visible; project })
  | Some _ | None -> t
;;

let add_to_group t source content =
  let group, t =
    match Map.find t.groups content with
    | Some group -> { group with sources = Set.add group.sources source }, t
    | None ->
      (* Bound the derived posting allocation per content group and workspace.
         Fallback still verifies current documents exactly. *)
      let maximum = Int.min 4096 (2_000_000 - t.gram_count) in
      let grams = group_grams content ~maximum in
      let group = { Group.content; sources = Source.Set.singleton source; grams } in
      let t =
        match grams with
        | None -> { t with fallback = Set.add t.fallback content }
        | Some grams ->
          let postings =
            Array.fold grams ~init:t.postings ~f:(fun postings gram ->
              Map.update postings gram ~f:(fun prev ->
                Set.add (Option.value prev ~default:Content.Set.empty) content))
          in
          { t with postings; gram_count = t.gram_count + Array.length grams }
      in
      group, t
  in
  { t with groups = Map.set t.groups ~key:group.content ~data:group }, group.content
;;

let remove_from_group t source content =
  let group = Map.find_exn t.groups content in
  let sources = Set.remove group.sources source in
  if not (Set.is_empty sources)
  then { t with groups = Map.set t.groups ~key:content ~data:{ group with sources } }
  else (
    let t = { t with groups = Map.remove t.groups content } in
    match group.grams with
    | None -> { t with fallback = Set.remove t.fallback content }
    | Some grams ->
      let postings =
        Array.fold grams ~init:t.postings ~f:(fun postings gram ->
          Map.change postings gram ~f:(fun prev ->
            Option.bind prev ~f:(fun ids ->
              let remaining = Set.remove ids content in
              Option.some_if (not (Set.is_empty remaining)) remaining)))
      in
      { t with postings; gram_count = t.gram_count - Array.length grams })
;;

let remove t source =
  match Map.find t.entries source with
  | None -> t
  | Some entry ->
    let t = remove_from_group t source entry.content in
    let t =
      change_target t entry.document.target ~f:(fun group ->
        { group with sources = Set.remove group.sources source })
    in
    { t with entries = Map.remove t.entries source }
;;

let set t (document : Search.Document.t) =
  let source = document.source in
  let t, previous =
    match Map.find t.entries source with
    | Some entry when not (Entity_ref.equal entry.document.target document.target) ->
      remove t source, None
    | previous -> t, previous
  in
  let content = Content.of_document document in
  let t, content =
    match previous with
    | Some entry when Int.equal (Content.compare entry.content content) 0 ->
      t, entry.content
    | Some entry -> add_to_group (remove_from_group t source entry.content) source content
    | None -> add_to_group t source content
  in
  let t =
    match previous with
    | Some _ -> t
    | None ->
      change_target t document.target ~f:(fun group ->
        { group with sources = Set.add group.sources source })
  in
  { t with entries = Map.set t.entries ~key:source ~data:{ document; content } }
;;

let count t ~include_archived =
  if include_archived then Map.length t.entries else t.visible_count
;;

let target_count (group : Target.t) ~include_archived =
  if include_archived || group.visible then Set.length group.sources else 0
;;

let count_target t target ~include_archived =
  Option.value_map (Map.find t.by_target target) ~default:0 ~f:(fun group ->
    target_count group ~include_archived)
;;

let count_project t project ~include_archived =
  Option.value_map (Map.find t.by_project project) ~default:0 ~f:(fun count ->
    if include_archived then count.total else count.visible)
;;

let postings_for_text t text =
  if String.length text < 3
  then None
  else
    Some
      (with_return (fun return ->
         let seen = Int.Hash_set.create () in
         let postings = ref [] in
         iter_grams text ~f:(fun gram ->
           if not (Hash_set.mem seen gram)
           then (
             Hash_set.add seen gram;
             match Map.find t.postings gram with
             | None -> return.return []
             | Some sources -> postings := sources :: !postings));
         List.sort !postings ~compare:(fun left right ->
           Int.compare (Set.length left) (Set.length right))))
;;

let candidate_sources t groups ~maximum =
  (* A dense posting often represents few distinct texts and many sources.
     Inspect each matching group's cardinality before merging its sources. *)
  with_return (fun return ->
    let total = ref 0 in
    let sets =
      Sequence.fold groups ~init:[] ~f:(fun sets key ->
        let sources = (Map.find_exn t.groups key).sources in
        total := !total + Set.length sources;
        if !total > maximum then return.return None;
        sources :: sets)
    in
    Some (Set.union_list (module Source) sets))
;;

let candidates t ~text ~kinds ~include_archived ~targets ~scope ~count_mode =
  let in_scope =
    Option.map targets ~f:(fun targets ->
      List.filter_map targets ~f:(fun target ->
        match Map.find t.by_target target with
        | Some group when include_archived || group.visible -> Some group.sources
        | Some _ | None -> None)
      |> Set.union_list (module Source))
  in
  let documents sources =
    Sequence.map sources ~f:(fun source -> Map.find_exn t.entries source)
  in
  let scoped sources =
    match in_scope with
    | None -> Set.to_sequence sources
    | Some scope ->
      let smaller, larger =
        if Set.length sources <= Set.length scope then sources, scope else scope, sources
      in
      Set.to_sequence smaller |> Sequence.filter ~f:(Set.mem larger)
  in
  let all_entries () =
    match in_scope with
    | None -> Map.to_sequence t.entries |> Sequence.map ~f:snd
    | Some sources -> documents (Set.to_sequence sources)
  in
  let maximum =
    Option.value_map in_scope ~default:(Map.length t.entries) ~f:Set.length / 2
  in
  let select groups =
    let maximum =
      match count_mode with
      | Search.Count_mode.Exact -> maximum
      | Bounded -> Int.max_value
    in
    match candidate_sources t groups ~maximum with
    | None -> all_entries ()
    | Some sources -> documents (scoped sources)
  in
  let fallback = Set.to_sequence t.fallback in
  let entries =
    match postings_for_text t text with
    | None -> all_entries ()
    | Some [] ->
      if Set.length t.fallback > maximum then all_entries () else select fallback
    (* Any large posting warrants ordered scanning. This avoids collecting
       thousands of content groups before a bounded page can read its first item. *)
    | Some (rarest :: _) when Set.length rarest + Set.length t.fallback > maximum ->
      all_entries ()
    | Some (rarest :: others) ->
      let rarest_count = Set.length rarest in
      let others =
        (* Intersect a few selective postings before exact verification. *)
        List.take_while others ~f:(fun groups -> Set.length groups <= 2 * rarest_count)
        |> fun selective -> List.take selective 2
      in
      let indexed =
        Set.to_sequence rarest
        |> Sequence.filter ~f:(fun key ->
          List.for_all others ~f:(fun posting -> Set.mem posting key))
      in
      select (Sequence.append indexed fallback)
  in
  Sequence.filter_map entries ~f:(fun entry ->
    if
      Option.for_all kinds ~f:(fun accepted ->
        List.mem accepted (Source.kind entry.document.source) ~equal:String.equal)
      && scope entry.document.target
    then Some entry.document
    else None)
;;
