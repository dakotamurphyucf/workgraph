open Core
open Workgraph

let unwrap = Disk.unwrap

let () =
  Eio_main.run (fun env ->
    let fs = Eio.Stdenv.fs env in
    let root, readme =
      match Sys.get_argv () with
      | [| _; root; readme |] -> root, readme
      | _ -> failwith "usage: main ROOT README"
    in
    let prose =
      Eio.Path.load Eio.Path.(fs / readme)
      |> String.map ~f:(fun char -> if Char.to_int char < 128 then char else ' ')
    in
    let actor = Id.Actor.of_string "bench" |> unwrap in
    let workspace = Id.Workspace.of_string "bench" |> unwrap in
    Store.create ~fs ~root ~workspace ~name:"Bench" ~creation_token:(String.make 64 'a')
    |> unwrap;
    Eio.Switch.run (fun sw ->
      let store, state = Store.open_existing ~sw ~fs ~root |> unwrap in
      let state = ref state in
      let seq = ref 0 in
      let commit method_ params =
        Int.incr seq;
        let command =
          Domain_command.decode ~method_ ~params:(Json.obj params) |> unwrap
        in
        let prepared =
          State.prepare !state command ~actor ~timestamp:"fixture" |> unwrap
        in
        ignore
          (Store.commit
             store
             ~prepared
             ~key:(sprintf "bench:k%d" !seq)
             ~request_hash:(Json.hash (Int.to_string !seq))
           |> unwrap
           : Jsonaf.t);
        state := State.candidate prepared
      in
      for i = 0 to 15 do
        let head = if i = 6 then "rare resource phrase" else sprintf "resource %02d" i in
        let body =
          head ^ String.sub prose ~pos:(i * 1709) ~len:(65_536 - String.length head)
        in
        commit
          "resource.put_text"
          [ "resource_id", Json.string (sprintf "r%02d" i)
          ; "expected_revision", Json.int 0
          ; "title", Json.string "Resource"
          ; "text", Json.string body
          ]
      done;
      let resources =
        State.search_resources !state ~params:(Json.obj [ "text", Json.string "x" ])
        |> unwrap
      in
      let read () = Store.capture_search_texts store ~resources |> unwrap in
      let clock = Eio.Stdenv.mono_clock env in
      let time f =
        let start = Eio.Time.Mono.now clock in
        let result = f () in
        Mtime.span start (Eio.Time.Mono.now clock) |> Mtime.Span.to_float_ns, result
      in
      let log format =
        ksprintf (fun s -> Eio.Flow.copy_string s (Eio.Stdenv.stdout env)) format
      in
      let measure n label f =
        let elapsed = Array.init n ~f:(fun _ -> fst (time f)) in
        Array.sort elapsed ~compare:Float.compare;
        log
          "%s median %.2f us p95 %.2f us\n"
          label
          (elapsed.(n / 2) /. 1000.)
          (elapsed.((n * 95 / 100) - 1) /. 1000.)
      in
      Gc.full_major ();
      let initial_words = (Gc.stat ()).live_words in
      let ns, capture = time read in
      Gc.full_major ();
      log
        "cold read %.1f us with %d extra live bytes (cache plus capture)\n"
        (ns /. 1000.)
        (((Gc.stat ()).live_words - initial_words) * (Sys.word_size_in_bits / 8));
      measure 400 "warm read" read;
      let after_append =
        Array.init 40 ~f:(fun i ->
          commit
            "ticket.create"
            [ "ticket_id", Json.string (sprintf "t%02d" i)
            ; "title", Json.string "append"
            ];
          fst (time read))
      in
      Array.sort after_append ~compare:Float.compare;
      log
        "changed read median %.2f us p95 %.2f us\n"
        (after_append.(20) /. 1000.)
        (after_append.(37) /. 1000.);
      let plain = Search.Text.Capture.texts capture in
      let shapes =
        [ "miss", "qzvn-absent"
        ; "selective", "rare resource phrase"
        ; "dense", "the"
        ; "short", "ql"
        ]
      in
      for round = 1 to 2 do
        List.iter shapes ~f:(fun (label, text) ->
          let params =
            Json.obj
              [ "text", Json.string text
              ; "limit", Json.int 5
              ; "kinds", `Array [ Json.string "resource_text" ]
              ]
          in
          let unindexed () =
            State.query_with_texts
              !state
              ~resource_texts:plain
              ~method_:"search.query"
              ~params
            |> unwrap
          in
          let indexed () =
            State.query_with_text_capture
              !state
              ~resource_texts:capture
              ~method_:"search.query"
              ~params
            |> unwrap
          in
          let expected = unindexed () in
          let elapsed, actual = time indexed in
          if round = 1 && String.equal label "miss"
          then log "first filtered search %.2f us\n" (elapsed /. 1000.);
          assert (String.equal (Json.canonical expected) (Json.canonical actual));
          measure 100 (label ^ " exact") unindexed;
          measure 100 (label ^ " filtered") indexed)
      done;
      Store.close store))
;;
