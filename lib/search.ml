open Core

module Source = struct
  type t =
    | Workspace of Id.Workspace.t
    | Project of Id.Project.t
    | Milestone of Id.Milestone.t
    | Ticket of Id.Ticket.t
    | Comment of Id.Comment.t
    | Handoff of Id.Ticket.t
    | Resource of Id.Resource.t
    | Resource_text of Id.Resource.t
    | Fact of
        { scope : Entity_ref.t
        ; key : string
        }
  [@@deriving sexp, compare]

  let kind = function
    | Workspace _ -> "workspace"
    | Project _ -> "project"
    | Milestone _ -> "milestone"
    | Ticket _ -> "ticket"
    | Comment _ -> "comment"
    | Handoff _ -> "handoff"
    | Resource _ -> "resource"
    | Resource_text _ -> "resource_text"
    | Fact _ -> "fact"
  ;;

  let json t ~revision =
    let id =
      match t with
      | Workspace id -> Id.Workspace.to_string id
      | Project id -> Id.Project.to_string id
      | Milestone id -> Id.Milestone.to_string id
      | Ticket id | Handoff id -> Id.Ticket.to_string id
      | Comment id -> Id.Comment.to_string id
      | Resource id | Resource_text id -> Id.Resource.to_string id
      | Fact { scope; key } -> Json.canonical (Entity_ref.jsonaf_of_t scope) ^ ":" ^ key
    in
    match t with
    | Fact { scope; key } ->
      Json.obj
        [ "kind", Json.string "fact"
        ; "scope", Entity_ref.jsonaf_of_t scope
        ; "key", Json.string key
        ; "revision", Json.int revision
        ]
    | Workspace _
    | Project _
    | Milestone _
    | Ticket _
    | Comment _
    | Handoff _
    | Resource _
    | Resource_text _ ->
      Json.obj
        [ "kind", Json.string (kind t)
        ; "id", Json.string id
        ; "revision", Json.int revision
        ]
  ;;
end

module Document = struct
  type t =
    { source : Source.t
    ; target : Entity_ref.t
    ; revision : int
    ; fields : (string * string) list
    }
end

module Signature = struct
  type t = int

  let empty = 0
  let union left right = left lor right
  let may_match t ~query = t land query = query

  let of_text text =
    let folded i = Char.to_int (Char.lowercase text.[i]) in
    let rec loop i previous bits =
      if i = String.length text
      then bits
      else (
        let current = folded i in
        let bit = previous * 31 lxor current mod (Sys.int_size_in_bits - 1) in
        loop (i + 1) current (bits lor (1 lsl bit)))
    in
    if String.is_empty text then empty else loop 1 (folded 0) empty
  ;;
end

module Text = struct
  type outcome =
    | Content of
        { text : string
        ; total_bytes : int
        }
    | Invalid_utf8

  type t =
    { id : Id.Resource.t
    ; version : int
    ; digest : string
    ; outcome : outcome
    }

  module Trigrams = struct
    let bytes = 1024

    let fold text ~init ~f =
      let folded i = Char.to_int (Char.lowercase text.[i]) in
      let rec loop i first second acc =
        if i = String.length text
        then acc
        else (
          let third = folded i in
          let index =
            first * 2521 lxor (second * 4919) lxor (third * 8191) land ((bytes * 8) - 1)
          in
          loop (i + 1) second third (f acc index))
      in
      if String.length text < 3 then init else loop 2 (folded 0) (folded 1) init
    ;;

    let of_text text =
      let bits = Bytes.make bytes '\000' in
      fold text ~init:() ~f:(fun () index ->
        let byte = index lsr 3 in
        let mask = 1 lsl (index land 7) in
        let value = Char.to_int (Bytes.get bits byte) in
        Bytes.set bits byte (Char.of_int_exn (value lor mask)));
      Bytes.to_string bits
    ;;

    let query text = fold text ~init:[] ~f:(fun grams index -> index :: grams)

    let may_match bits grams =
      List.for_all grams ~f:(fun index ->
        let mask = 1 lsl (index land 7) in
        Char.to_int bits.[index lsr 3] land mask <> 0)
    ;;
  end

  module Indexed_outcome = struct
    type signature =
      { text : string
      ; bits : string option Atomic.t
      }

    type t =
      { outcome : outcome
      ; trigrams : signature option
      }

    let create outcome =
      let trigrams =
        match outcome with
        | Content { text; _ } when String.length text >= 256 ->
          Some { text; bits = Atomic.make None }
        | Content _ | Invalid_utf8 -> None
      in
      { outcome; trigrams }
    ;;

    let bits { text; bits } =
      match Atomic.get bits with
      | Some index -> index
      | None ->
        let index = Trigrams.of_text text in
        (* Each builder reads the same immutable text. A concurrent query may
           finish first. Publish at most one complete copy without a lock. *)
        ignore (Atomic.compare_and_set bits None (Some index) : bool);
        index
    ;;
  end

  type extracted = t

  module Capture = struct
    type indexed =
      { id : Id.Resource.t
      ; version : int
      ; digest : string
      ; indexed_outcome : Indexed_outcome.t
      }

    type t =
      { texts : extracted list
      ; signatures : Indexed_outcome.signature option Id.Resource.Map.t
      }

    let of_texts texts = { texts; signatures = Id.Resource.Map.empty }

    let of_indexed_texts entries =
      let texts, signatures =
        List.fold_right
          entries
          ~init:([], Id.Resource.Map.empty)
          ~f:(fun { id; version; digest; indexed_outcome } (texts, signatures) ->
            let { Indexed_outcome.outcome; trigrams } = indexed_outcome in
            let data = if Map.mem signatures id then None else trigrams in
            let text : extracted = { id; version; digest; outcome } in
            text :: texts, Map.set signatures ~key:id ~data)
      in
      { texts; signatures }
    ;;

    let texts t = t.texts

    let may_match t ~text =
      if Map.is_empty t.signatures || String.length text < 3
      then fun _ -> true
      else (
        let query = Trigrams.query text in
        fun id ->
          match Map.find t.signatures id with
          | Some (Some signature) ->
            Trigrams.may_match (Indexed_outcome.bits signature) query
          | Some None | None -> true)
    ;;
  end
end

let kinds =
  [ "workspace"
  ; "project"
  ; "milestone"
  ; "ticket"
  ; "comment"
  ; "handoff"
  ; "resource"
  ; "resource_text"
  ; "fact"
  ]
;;

type results =
  { items : Jsonaf.t list
  ; total : int
  }

module Match = struct
  type t =
    { field : string
    ; match_offset : int
    ; match_bytes : int
    ; snippet_offset : int
    ; snippet : string
    }
end

module Item = struct
  type t =
    { source : Source.t
    ; target : Entity_ref.t
    ; revision : int
    ; matches : Match.t list
    }
end

module Results = struct
  type t =
    { items : Item.t list
    ; total : int
    }
end

module Count_mode = struct
  type t =
    | Exact
    | Bounded
  [@@deriving equal]
end

module Page = struct
  type remaining =
    | Exact of int
    | Bounded of int option

  type t =
    { items : Item.t list
    ; remaining : remaining
    }
end

module Pattern = struct
  type t =
    { exact : String.Search_pattern.t
    ; shifts : int array option
    ; last : int
    }

  let byte_index char = Char.to_int (Char.lowercase char)

  let create text =
    let length = String.length text in
    let last = length - 1 in
    let exact = String.Search_pattern.create ~case_sensitive:false text in
    let shifts =
      if length < 4
      then None
      else (
        let shifts = Array.create ~len:256 length in
        String.iteri text ~f:(fun index char -> shifts.(byte_index char) <- last - index);
        Some shifts)
    in
    { exact; shifts; last }
  ;;

  let index t ~in_:text =
    match t.shifts with
    | None -> String.Search_pattern.index t.exact ~in_:text
    | Some shifts ->
      let length = String.length text in
      (* Align the window's last byte with its rightmost position in the pattern,
         or skip the window if the byte is absent. Once that byte can match,
         KMP handles the remaining search, including repetitive text, in linear time. *)
      let rec seek right =
        if right >= length
        then None
        else (
          let shift = shifts.(byte_index text.[right]) in
          if shift = 0
          then String.Search_pattern.index t.exact ~pos:(right - t.last) ~in_:text
          else seek (right + shift))
      in
      seek t.last
  ;;
end

let collect documents ~text ~kinds ~offset ~limit ~count_mode =
  if String.is_empty (String.strip text) || String.length text > 256
  then Json.fail Invalid_argument "search text requires 1..256 bytes";
  if offset < 0 || limit < 1 || limit > 100
  then Json.fail Invalid_argument "invalid search page";
  let needle = Pattern.create text in
  let match_bytes = String.length text in
  let item document matches : Item.t =
    let matches =
      List.map matches ~f:(fun (field, text, position) ->
        let start =
          Query_budget.prefix_length text ~max_bytes:(Int.max 0 (position - 80))
        in
        let stop = Query_budget.prefix_length text ~max_bytes:(start + 512) in
        let snippet = String.sub text ~pos:start ~len:(stop - start) in
        { Match.field
        ; match_offset = position
        ; match_bytes
        ; snippet_offset = start
        ; snippet
        })
    in
    { source = document.Document.source
    ; target = document.target
    ; revision = document.revision
    ; matches
    }
  in
  let accepts =
    match kinds with
    | None -> fun _ -> true
    | Some kinds ->
      fun document ->
        List.mem kinds (Source.kind document.Document.source) ~equal:String.equal
  in
  let items = ref [] in
  let total = ref 0 in
  let bounded = Count_mode.equal count_mode Bounded in
  let exhausted =
    with_return (fun stop ->
      Sequence.iter documents ~f:(fun (document : Document.t) ->
        if accepts document
        then (
          let page_full = !total - offset >= limit in
          if !total < offset || page_full
          then (
            let found =
              List.exists document.fields ~f:(fun (_, text) ->
                Option.is_some (Pattern.index needle ~in_:text))
            in
            if found
            then (
              if bounded && page_full then stop.return false;
              incr total))
          else (
            let matches =
              List.filter_map document.fields ~f:(fun (field, text) ->
                Option.map (Pattern.index needle ~in_:text) ~f:(fun position ->
                  field, text, position))
            in
            if not (List.is_empty matches)
            then (
              items := item document matches :: !items;
              incr total))));
      true)
  in
  { Results.items = List.rev !items; total = !total }, exhausted
;;

let typed_page documents ~text ~kinds ~offset ~limit ~count_mode : Page.t =
  let { Results.items; total }, exhausted =
    collect documents ~text ~kinds ~offset ~limit ~count_mode
  in
  let remaining =
    let remaining = Int.max 0 (total - offset - List.length items) in
    match count_mode with
    | Exact -> Page.Exact remaining
    | Bounded -> Page.Bounded (Option.some_if exhausted remaining)
  in
  { items; remaining }
;;

let typed_matches documents ~text ~kinds ~offset ~limit =
  let compare a b = Source.compare a.Document.source b.Document.source in
  let documents =
    if List.is_sorted documents ~compare then documents else List.sort documents ~compare
  in
  fst (collect (Sequence.of_list documents) ~text ~kinds ~offset ~limit ~count_mode:Exact)
;;

let matches documents ~text ~kinds ~offset ~limit : results =
  let results = typed_matches documents ~text ~kinds ~offset ~limit in
  let items =
    List.map results.items ~f:(fun item ->
      let matches =
        List.map item.Item.matches ~f:(fun value ->
          Json.obj
            [ "field", Json.string value.Match.field
            ; "match_offset", Json.int value.match_offset
            ; "match_bytes", Json.int value.match_bytes
            ; "snippet_offset", Json.int value.snippet_offset
            ; "snippet", Json.string value.snippet
            ])
      in
      Json.obj
        [ "source", Source.json item.source ~revision:item.revision
        ; "target", Entity_ref.jsonaf_of_t item.target
        ; "matches", `Array matches
        ])
  in
  { items; total = results.total }
;;
