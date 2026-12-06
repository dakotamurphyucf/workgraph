open Core
open Workgraph

let () =
  Eio_main.run (fun env ->
    let workspace = Id.Workspace.of_string "bench" |> Disk.unwrap in
    let actor = Id.Actor.of_string "bench" |> Disk.unwrap in
    let state = ref (State.empty ~workspace ~name:"Query fixture" |> Disk.unwrap) in
    let apply commands =
      let prepared =
        State.prepare
          !state
          (Domain_command.Batch commands)
          ~actor
          ~timestamp:"2026-10-07T00:00:00Z"
        |> Disk.unwrap
      in
      state := State.candidate prepared
    in
    let count = 1000 in
    let comments_per_ticket =
      match Sys.get_argv () with
      | [| _ |] -> 1
      | [| _; value |] | [| _; value; "bounded" |] -> Int.of_string value
      | _ -> failwith "usage: query_bench [comments-per-ticket [bounded]]"
    in
    List.init count ~f:(fun i ->
      let id = Id.Ticket.of_string (sprintf "t%04d" i) |> Disk.unwrap in
      Domain_command.Ticket_create
        { id
        ; title =
            (if i = count - 1 then "Search fixture selective-marker" else "Search fixture")
        ; description = String.make 512 'x'
        ; project = None
        ; parent = None
        ; milestone = None
        })
    |> List.chunks_of ~length:32
    |> List.iter ~f:apply;
    List.init (count * comments_per_ticket) ~f:(fun i ->
      let ticket = Id.Ticket.of_string (sprintf "t%04d" (i % count)) |> Disk.unwrap in
      Domain_command.Comment_add
        { id = None
        ; target = Entity_ref.Ticket ticket
        ; reply_to = None
        ; kind = Progress
        ; body = "Needle progress " ^ String.make 512 'x'
        })
    |> List.chunks_of ~length:32
    |> List.iter ~f:apply;
    Gc.full_major ();
    Eio.Flow.copy_string
      (sprintf
         "fixture_live_bytes %d\n"
         ((Gc.stat ()).live_words * (Sys.word_size_in_bits / 8)))
      (Eio.Stdenv.stdout env);
    let clock = Eio.Stdenv.mono_clock env in
    let samples = 100 in
    let measure label method_ params =
      let query () = State.query !state ~method_ ~params |> Disk.unwrap in
      let reference = query () |> Json.canonical in
      Gc.full_major ();
      let words = Gc.allocated_words () in
      let elapsed =
        Array.init samples ~f:(fun _ ->
          let start = Eio.Time.Mono.now clock in
          ignore (query () : Jsonaf.t);
          Mtime.span start (Eio.Time.Mono.now clock) |> Mtime.Span.to_float_ns)
      in
      let bytes =
        (Gc.allocated_words () - words) * (Sys.word_size_in_bits / 8) / samples
      in
      Array.sort elapsed ~compare:Float.compare;
      Eio.Flow.copy_string
        (sprintf
           "%s median %.1f us, p95 %.1f us, %d allocated bytes, %d response bytes, %s\n"
           label
           (elapsed.(49) /. 1000.)
           (elapsed.(94) /. 1000.)
           bytes
           (String.length reference)
           Digestif.SHA256.(to_hex (digest_string reference)))
        (Eio.Stdenv.stdout env)
    in
    let page fields = Json.obj (("limit", Json.int 5) :: fields) in
    measure "ticket.context" "ticket.context" (page [ "ticket_id", Json.string "t0500" ]);
    measure "workspace.overview" "workspace.overview" (page []);
    List.iter
      [ "selective", "selective-marker"
      ; "dense", "needle"
      ; "missing", "absent phrase"
      ; "short", "x"
      ]
      ~f:(fun (label, text) ->
        measure ("search." ^ label) "search.query" (page [ "text", Json.string text ]);
        if Array.length (Sys.get_argv ()) = 3
        then
          measure
            ("search.bounded." ^ label)
            "search.query"
            (page [ "text", Json.string text; "count_mode", Json.string "bounded" ])))
;;
