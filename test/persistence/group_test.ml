open Core
open Workgraph

let ok = Disk.unwrap
let actor = Id.Actor.of_string "agent" |> ok
let workspace = Id.Workspace.of_string "group" |> ok

let with_directory f =
  Eio_main.run (fun env ->
    Eio.Switch.run (fun sw ->
      let fs = Eio.Stdenv.fs env in
      let nonce = Cstruct.create 16 in
      Eio.Flow.read_exact (Eio.Stdenv.secure_random env) nonce;
      let base = "/tmp/workgraph-group-" ^ Json.hash (Cstruct.to_string nonce) in
      Eio.Path.mkdir ~perm:0o700 Eio.Path.(fs / base);
      Exn.protect
        ~finally:(fun () -> Eio.Path.rmtree Eio.Path.(fs / base))
        ~f:(fun () -> f ~sw ~fs ~base)))
;;

let create ~fs ~root =
  Store.create ~fs ~root ~workspace ~name:"Group" ~creation_token:(String.make 64 'a')
  |> ok
;;

let with_store ~sw ~fs ~root f =
  let store, state = Store.open_existing ~sw ~fs ~root |> ok in
  Exn.protect ~finally:(fun () -> Store.close store) ~f:(fun () -> f store state)
;;

let comment id ?reply_to body =
  Domain_command.Comment_add
    { id = Some (Id.Comment.of_string id |> ok)
    ; target = Entity_ref.Workspace
    ; reply_to = Option.map reply_to ~f:(fun id -> Id.Comment.of_string id |> ok)
    ; kind = Discussion.Kind.Comment
    ; body
    }
;;

let prepare state command = State.prepare state command ~actor ~timestamp:"fixture" |> ok
let key name = "agent:" ^ name

let add group name prepared =
  Store.add_to_commit_group group ~prepared ~key:(key name) ~request_hash:(Json.hash name)
;;

let require_added = function
  | Ok added -> added
  | Error Store.Group_full -> failwith "transaction unexpectedly exceeded group capacity"
  | Error (Transaction_rejected problem) -> failwith problem.message
;;

let outcome = function
  | Ok _ -> "committed"
  | Error problem -> Problem.wire_name problem.Problem.kind
;;

let equal_responses expected actual =
  List.equal
    String.equal
    (List.map expected ~f:Json.canonical)
    (List.map actual ~f:Json.canonical)
;;

let%expect_test "group adopts an exact orphan without replacing its payload" =
  with_directory (fun ~sw ~fs ~base ->
    let reference = base ^ "/reference" in
    let target = base ^ "/target" in
    create ~fs ~root:reference;
    create ~fs ~root:target;
    let commit_two store state =
      let first = prepare state (comment "first" "First") in
      let second =
        prepare (State.candidate first) (comment "second" ~reply_to:"first" "Second")
      in
      let group, first_response =
        add (Store.begin_commit_group store |> ok) "first" first |> require_added
      in
      let group, second_response = add group "second" second |> require_added in
      Store.commit_group store group |> ok;
      [ first_response; second_response ]
    in
    let expected = with_store ~sw ~fs ~root:reference commit_two in
    let reference_transactions = Eio.Path.(fs / reference / "transactions") in
    let filenames =
      Eio.Path.read_dir reference_transactions |> List.sort ~compare:String.compare
    in
    let first_file, second_file =
      match filenames with
      | [ first; second ] -> first, second
      | _ -> failwith "expected exactly two reference transactions"
    in
    let orphan = Eio.Path.(fs / target / "transactions" / first_file) in
    Eio.Path.save
      ~create:(`Exclusive 0o600)
      orphan
      (Disk.read Eio.Path.(reference_transactions / first_file));
    let inode () = (Eio.Path.stat ~follow:false orphan).ino in
    let orphan_inode = inode () in
    with_store ~sw ~fs ~root:target (fun store state ->
      print_s [%sexp (State.revision state : int)];
      print_s
        [%sexp
          (Option.is_none (Store.lookup_receipt store ~key:(key "first") |> ok) : bool)];
      let actual = commit_two store state in
      print_s [%sexp (equal_responses expected actual : bool)];
      print_s [%sexp (Int64.equal orphan_inode (inode ()) : bool)]);
    print_s
      [%sexp
        (String.equal
           (Disk.read Eio.Path.(reference_transactions / second_file))
           (Disk.read Eio.Path.(fs / target / "transactions" / second_file))
         : bool)];
    with_store ~sw ~fs ~root:target (fun store state ->
      print_s [%sexp (State.revision state : int)];
      let actual =
        List.map [ "first"; "second" ] ~f:(fun name ->
          let receipt =
            Store.lookup_receipt store ~key:(key name) |> ok |> Option.value_exn
          in
          receipt.response)
      in
      print_s [%sexp (equal_responses expected actual : bool)]));
  [%expect
    {|
    0
    true
    true
    true
    true
    2
    true
    |}]
;;

let%expect_test "group bounds count and actual canonical bytes" =
  with_directory (fun ~sw ~fs ~base ->
    let root = base ^ "/workspace" in
    create ~fs ~root;
    with_store ~sw ~fs ~root (fun store state ->
      let start = Store.begin_commit_group store |> ok in
      let full, candidate =
        List.init 16 ~f:Int.to_string
        |> List.fold ~init:(start, state) ~f:(fun (group, state) name ->
          let id = "small-" ^ name in
          let prepared = prepare state (comment id "Small") in
          let group, _ = add group id prepared |> require_added in
          group, State.candidate prepared)
      in
      print_s [%sexp (Store.commit_group_at_capacity full : bool)];
      let rejected_as_full = function
        | Error Store.Group_full -> true
        | Error (Transaction_rejected problem) -> failwith problem.message
        | Ok _ -> false
      in
      print_s
        [%sexp
          (rejected_as_full
             (add full "extra" (prepare candidate (comment "extra" "Small")))
           : bool)];
      (* Each member has 1.25 MiB of input text. Escaping its quotes almost
         doubles that size in the transaction file. *)
      let large_commands prefix =
        let body = String.make 65_536 '"' in
        Domain_command.Batch
          (List.init 20 ~f:(fun i -> comment (prefix ^ Int.to_string i) body))
      in
      let first = prepare state (large_commands "first-") in
      let second = prepare (State.candidate first) (large_commands "second-") in
      let first_group, _ = add start "first" first |> require_added in
      print_s [%sexp (Store.commit_group_at_capacity first_group : bool)];
      print_s [%sexp (rejected_as_full (add first_group "second" second) : bool)];
      Store.commit_group store first_group |> ok;
      let next_group, _ =
        add (Store.begin_commit_group store |> ok) "second" second |> require_added
      in
      Store.commit_group store next_group |> ok;
      let transactions = Eio.Path.(fs / root / "transactions") in
      let encoded_sizes =
        Eio.Path.read_dir transactions
        |> List.map ~f:(fun name ->
          String.length (Disk.read Eio.Path.(transactions / name)))
      in
      let limit = 4 * 1024 * 1024 in
      print_s [%sexp (List.for_all encoded_sizes ~f:(fun size -> size <= limit) : bool)];
      print_s [%sexp (List.sum (module Int) encoded_sizes ~f:Fn.id > limit : bool)]));
  [%expect
    {|
    true
    true
    false
    true
    true
    true
    |}]
;;

let%expect_test "a singleton probes replaced storage even for a stale candidate" =
  with_directory (fun ~sw ~fs ~base ->
    let root = base ^ "/workspace" in
    create ~fs ~root;
    with_store ~sw ~fs ~root (fun store state ->
      let prepared = prepare state (comment "stale" "Original") in
      let commit name =
        Store.commit store ~prepared ~key:(key name) ~request_hash:(Json.hash name)
      in
      commit "original" |> ok |> ignore;
      let transactions = Eio.Path.(fs / root / "transactions") in
      Eio.Path.rename transactions Eio.Path.(fs / root / "displaced-transactions");
      Eio.Path.symlink ~link_to:"displaced-transactions" transactions;
      print_endline (outcome (commit "stale"));
      print_endline (outcome (Store.lookup_receipt store ~key:(key "original")))));
  [%expect
    {|
    Corrupt_store
    Outcome_unknown
    |}]
;;
