"""Real captured pagination families, exact filters and stale guard preservation."""
import base64
import json
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import unittest

EXE = str(Path(sys.argv.pop(1)).resolve())


def frame(flow):
    def exact(n):
        result = b""
        while len(result) < n:
            data = flow.recv(n-len(result))
            if not data:
                raise EOFError("incomplete frame")
            result += data
        return result
    header = exact(4)
    body = exact(struct.unpack(">I", header)[0])
    return header + body, json.loads(body)


class Proxy:
    def __init__(self, path, upstream, method, after_first):
        self.path, self.upstream, self.method = path, upstream, method
        self.after_first = after_first
        self.requests, self.responses, self.error = [], [], None
        self.stop = threading.Event()
        self.listener = socket.socket(socket.AF_UNIX)
        self.listener.bind(str(path))
        self.listener.listen()
        self.listener.settimeout(.1)
        self.thread = threading.Thread(target=self.run)
        self.thread.start()

    def run(self):
        try:
            while not self.stop.is_set():
                try:
                    incoming, _ = self.listener.accept()
                except socket.timeout:
                    continue
                with incoming, socket.socket(socket.AF_UNIX) as upstream:
                    incoming.settimeout(5)
                    upstream.settimeout(5)
                    encoded, request = frame(incoming)
                    upstream.connect(str(self.upstream))
                    upstream.sendall(encoded)
                    encoded, response = frame(upstream)
                    if request["method"] == self.method:
                        self.requests.append(request)
                        self.responses.append(response)
                        if len(self.requests) == 1:
                            self.after_first()
                    incoming.sendall(encoded)
        except Exception as error:
            self.error = error
        finally:
            self.listener.close()

    def close(self):
        self.stop.set()
        self.thread.join(6)
        assert not self.thread.is_alive() and self.error is None, self.error


class PaginationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="wg-page-", dir="/tmp")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.socket = self.root / "s"
        self.log = (self.root / "daemon.log").open("w")
        self.addCleanup(self.log.close)
        self.daemon = subprocess.Popen([EXE, "serve", str(self.root / "registry"), str(self.socket), "--history-durability", "durable"], stdout=subprocess.DEVNULL, stderr=self.log)
        self.addCleanup(self.shutdown)
        deadline = time.monotonic()+10
        while time.monotonic() < deadline:
            if self.socket.exists() and self.cli("request", self.socket, "daemon.health", expected=None).returncode == 0:
                break
            assert self.daemon.poll() is None
            time.sleep(.02)
        else:
            self.fail("daemon startup failed")
        self.counter = 0
        self.write("workspace.create", name="Work", root=str(self.root / "workspace"))
        self.write("project.create", project_id="p", title="Project")
        self.write("project.create", project_id="q", title="Other")
        for name, project in [("a","p"),("b","p"),("c","p"),("d","q")]:
            self.write("ticket.create", ticket_id=name, title=name, project_id=project)

    def shutdown(self):
        if self.daemon.poll() is None:
            self.daemon.terminate()
            self.daemon.wait(10)

    def cli(self, *args, expected=0):
        result = subprocess.run([EXE, *map(str,args)], capture_output=True, timeout=15)
        if expected is not None:
            self.assertEqual(result.returncode, expected, (args,result.stdout,result.stderr))
        return result

    def write(self, method, **params):
        self.counter += 1
        params = dict(workspace_id="w", actor_id="a", mutation_id="m"+str(self.counter), **params)
        return json.loads(self.cli("call", self.socket, method, json.dumps(params)).stdout)["result"]

    def read(self, method, **params):
        return json.loads(self.cli("call", self.socket, method, json.dumps(dict(workspace_id="w",**params))).stdout)["result"]

    def single(self, method, params=None, address=None, workspace=True):
        args = ["request", address or self.socket, method]
        if workspace:
            args += ["--workspace-id", "w"]
        for key, value in (params or {}).items():
            args += ["--json-field", key, json.dumps(value)]
        return json.loads(self.cli(*args).stdout)["result"]

    def follow(self, request, expected=0):
        saved = self.root / "next-request.json"
        saved.write_text(json.dumps(request))
        return json.loads(self.cli("retry", self.socket, saved, expected=expected).stdout)

    def collect(self, method, params=None, options=(), expected=0, address=None):
        args = ["request", address or self.socket, method, "--workspace-id", "w", "--paginate", *options]
        for key, value in (params or {}).items():
            args += ["--json-field", key, json.dumps(value)]
        return json.loads(self.cli(*args, expected=expected).stdout)["result"]

    def proxy(self, method, action):
        proxy = Proxy(self.root / "proxy", self.socket, method, action)
        self.addCleanup(proxy.close)
        return proxy

    def test_recovery_lists_cli_and_raw_socket(self):
        for method, revision in [("recovery.list", "query_revision"),
                                 ("ticket.recovery.list", "workspace_revision")]:
            with self.subTest(method=method):
                request = {"jsonrpc": "2.0", "workgraph_api": "0.7", "id": "recovery",
                           "method": method, "params": {"workspace_id": "w"}}
                body = json.dumps(request).encode()
                with socket.socket(socket.AF_UNIX) as flow:
                    flow.settimeout(5)
                    flow.connect(str(self.socket))
                    flow.sendall(struct.pack(">I", len(body)) + body)
                    _, raw = frame(flow)
                self.assertIn("result", raw, raw)
                self.assertIn(revision, raw["result"]["meta"])
                single = self.single(method)
                self.assertEqual(raw["result"]["data"], single["data"])
                self.assertEqual(raw["result"]["meta"][revision], single["meta"][revision])
                result = self.collect(method)
                self.assertTrue(result["data"]["pagination"]["complete"])

    def test_ticket_recovery_continuation_uses_workspace_revision(self):
        self.write("run.register", target_run_id="owner", objective="Recovery test")
        for number in range(2):
            self.write("ticket.claim", ticket_id="a", run_id="owner")
            ticket = self.read("ticket.context", ticket_id="a")["data"]["ticket"]
            self.write("ticket.recover", ticket_id="a", expected_revision=ticket["revision"],
                       recovery_id="recovery-" + str(number), old_actor_id="a", old_run_id="owner",
                       token=ticket["claim"]["token"],
                       expected_lease_revision=ticket["claim"]["lease"]["revision"],
                       confirmation="isolated", disposition="requeue", reason="Sandbox stopped")
        params = {"ticket_id": "a", "limit": "1"}
        first = self.single("ticket.recovery.list", params)
        metadata = first["meta"]["pagination"]
        revision = first["meta"]["workspace_revision"]
        self.assertEqual({"workspace_revision": revision}, metadata["capture"])
        next_request = metadata["next_request"]
        self.assertEqual(revision, next_request["params"]["expected_revision"])
        self.assertEqual("a", next_request["params"]["ticket_id"])
        second = self.follow(next_request)["result"]
        self.assertEqual({"recovery-0", "recovery-1"},
                         {p["data"]["items"][0]["request"]["recovery_id"] for p in [first, second]})
        collected = self.collect("ticket.recovery.list", params)
        self.assertTrue(collected["data"]["pagination"]["complete"])
        self.assertEqual(2, len(collected["data"]["pages"]))
        self.assertEqual([], self.single("ticket.recovery.list", {"ticket_id": "b"})["data"]["items"])
        proxy = self.proxy("ticket.recovery.list", lambda: self.write(
            "ticket.create", ticket_id="later-recovery", title="Changed workspace"))
        stale = self.collect("ticket.recovery.list", params, expected=1, address=proxy.path)
        self.assertEqual("Conflict", stale["data"]["pagination"]["problem"]["kind"])
        self.assertEqual(revision, proxy.requests[1]["params"]["expected_revision"])
        self.assertEqual("Conflict", self.follow(next_request, expected=1)["error"]["data"]["kind"])

    def test_planning_filters_and_exact_resume(self):
        first = self.collect("ticket.list", {"project_id":"p", "status":"todo", "limit":"1"}, options=["--page-limit","1"], expected=1)
        metadata = first["data"]["pagination"]
        self.assertEqual(metadata["stop"], "page_limit")
        request = metadata["next_request"]
        self.assertEqual(request["params"]["project_id"], "p")
        self.assertEqual(request["params"]["status"], "todo")
        self.assertEqual(request["params"]["at_revision"], first["data"]["pages"][0]["meta"]["workspace_revision"])
        rest = self.collect(request["method"], {k:v for k,v in request["params"].items() if k!="workspace_id"})
        items = [i for p in first["data"]["pages"]+rest["data"]["pages"] for i in p["data"]["items"]]
        self.assertEqual({i["ticket_id"] for i in items}, {"a","b","c"})
        self.assertTrue(rest["data"]["pagination"]["complete"])

    def test_ticket_context_has_independent_section_continuations(self):
        for i in range(3):
            self.write("ticket.create", ticket_id="child-" + str(i), title="Child", parent_ticket_id="a", project_id="p")
            self.write("comment.add", comment_id="update-" + str(i),
                       target={"kind": "ticket", "id": "a"}, body="Update " + str(i))
        first = self.single("ticket.context", {"ticket_id": "a", "limit": "1"})
        metadata = first["meta"]["pagination"]
        sections = {s["path"]: s for s in metadata["sections"]}
        self.assertFalse(metadata["complete"])
        self.assertIsNone(metadata["next_request"])
        self.assertTrue(sections["/data/resources"]["complete"])
        for path, key in [("/data/children", "children"), ("/data/updates", "updates")]:
            next_request = sections[path]["next_request"]
            self.assertEqual("ticket.context", next_request["method"])
            self.assertEqual("a", next_request["params"]["ticket_id"])
            self.assertEqual(first["meta"]["workspace_revision"], next_request["params"]["at_revision"])
            second = self.follow(next_request)["result"]
            self.assertEqual("1", second["data"][key]["offset"])
            self.assertNotEqual(first["data"][key]["items"], second["data"][key]["items"])
        self.write("ticket.create", ticket_id="late-context", title="Changed")
        self.assertEqual("Conflict", self.follow(sections["/data/children"]["next_request"], expected=1)["error"]["data"]["kind"])

    def test_expanded_messages_keep_both_captures_and_original_method(self):
        asked = self.write("request.ask", request_id="nested", title="Question", body="Original question",
                           resolver_id="a", recipients=[{"kind": "actor", "id": "a"}])["data"]
        self.write("request.resolve", request_id="nested", expected_revision="1", body="Answer")
        continuations = []
        for method, identity in [("thread.get", {"thread_id": asked["thread_id"]}),
                                 ("request.get", {"request_id": "nested"})]:
            self.assertTrue(self.single(method, identity)["meta"]["pagination"]["complete"])
            first = self.single(method, {**identity, "include_messages": True, "message_limit": "1"})
            metadata = first["meta"]["pagination"]
            section, = metadata["sections"]
            self.assertEqual("/data/related/messages", section["path"])
            next_request = section["next_request"]
            self.assertEqual(method, next_request["method"])
            self.assertEqual(first["meta"]["query_revision"], next_request["params"]["revision"])
            self.assertEqual(first["data"]["related"]["discussion_serial"], next_request["params"]["discussion_serial"])
            self.assertEqual(next_request["params"]["discussion_serial"], metadata["capture"]["discussion_serial"])
            following = self.single(method, {k: v for k, v in next_request["params"].items() if k != "workspace_id"})
            self.assertTrue(following["meta"]["pagination"]["complete"])
            self.assertEqual("Answer", following["data"]["related"]["messages"]["items"][0]["body"])
            continuations.append(next_request)
        self.write("comment.edit", comment_id=asked["question"]["comment_id"], expected_revision="1", body="Edited")
        for next_request in continuations:
            self.assertEqual("Conflict", self.follow(next_request, expected=1)["error"]["data"]["kind"])

    def test_ticket_fact_key_summary_continues_in_dedicated_listing(self):
        for key in ["first", "second"]:
            self.write("fact.put", scope={"kind": "ticket", "id": "a"}, key=key,
                       expected_revision="0", value={"text": key})
        first = self.single("ticket.context", {"ticket_id": "a", "limit": "1"})
        metadata = first["meta"]["pagination"]
        facts = next(s for s in metadata["sections"] if s["path"] == "/data/fact_keys")
        self.assertFalse(metadata["complete"])
        self.assertFalse(facts["complete"])
        self.assertEqual("/data", facts["response_path"])
        next_request = facts["next_request"]
        self.assertEqual("fact.keys", next_request["method"])
        self.assertEqual(first["meta"]["workspace_revision"], next_request["params"]["at_revision"])
        following = self.follow(next_request)["result"]
        self.assertEqual("second", following["data"]["items"][0]["key"])
        self.assertIsNone(following["data"]["next_offset"])

    def test_nested_clipping_retries_same_captured_page(self):
        asked = self.write("request.ask", request_id="clipped", title="Question", body="x" * 60000,
                           resolver_id="a", recipients=[{"kind": "actor", "id": "a"}])["data"]
        first = self.single("thread.get", {"thread_id": asked["thread_id"], "include_messages": True, "max_bytes": "4096"})
        section, = first["meta"]["pagination"]["sections"]
        self.assertEqual("server_field_omissions", section["stop"])
        self.assertIsNone(section["next_request"])
        retry = section["retry_request"]
        self.assertNotIn("message_offset", retry["params"])
        retry["params"]["max_bytes"] = "1048576"
        expanded = self.follow(retry)["result"]
        self.assertEqual("x" * 60000, expanded["data"]["related"]["messages"]["items"][0]["body"])

    def test_page_bytes_and_continuation_metadata_bytes_are_separate(self):
        for i in range(2):
            self.write("comment.add", comment_id="large-" + str(i),
                       target={"kind": "ticket", "id": "a"}, body="q" * 54000)
        params = {"target": {"kind": "ticket", "id": "a"}, "max_bytes": "1048576"}
        raw = self.read("comment.list", **params)
        page = self.single("comment.list", params)
        budget = page["meta"]["budget"]
        continuation = page["meta"]["pagination"]
        size = lambda value: len(json.dumps(value, separators=(",", ":"), ensure_ascii=False).encode())
        self.assertEqual("1048576", budget["max_bytes"])
        self.assertEqual(size(raw), int(budget["returned_bytes"]))
        self.assertGreater(size(raw), 108000)
        self.assertFalse(budget["truncated"])
        self.assertEqual("65536", continuation["max_bytes"])
        self.assertEqual(size(continuation), int(continuation["returned_bytes"]))
        self.assertLess(size(continuation), 1000)
        self.assertEqual(raw["data"], page["data"])

    def test_concurrent_change_is_conflict_without_refresh(self):
        proxy = self.proxy("ticket.list", lambda: self.write("ticket.create",ticket_id="later",title="Later",project_id="p"))
        result = self.collect("ticket.list", {"project_id":"p","limit":"1"}, expected=1,address=proxy.path)
        metadata = result["data"]["pagination"]
        self.assertEqual(metadata["stop"], "error")
        self.assertEqual(metadata["problem"]["kind"], "Conflict")
        self.assertEqual(len(result["data"]["pages"]),1)
        self.assertEqual(len(proxy.requests),2)
        self.assertEqual(proxy.requests[1]["params"]["at_revision"],proxy.responses[0]["result"]["meta"]["workspace_revision"])
        self.assertEqual(metadata["problem"], proxy.responses[1]["error"]["data"])

    def test_domain_revision_and_resource_target(self):
        for run in ["r1","r2"]:
            self.write("run.register",target_run_id=run,objective="Test")
        result = self.collect("run.list", {"limit":"1"})
        pages = result["data"]["pages"]
        self.assertEqual({p["meta"]["query_scope"] for p in pages},{"runs"})
        self.assertEqual(len({p["meta"]["query_revision"] for p in pages}),1)
        for n in ["one","two"]:
            put = self.write("resource.put_text",resource_id=n,expected_revision="0",title=n,text=n)
            self.write("resource.link",resource_id=n,expected_revision=put["data"]["revision"],target={"kind":"project","id":"p"})
        result = self.collect("resource.list", {"target":{"kind":"project","id":"p"},"limit":"1"})
        self.assertEqual({i["resource_id"] for p in result["data"]["pages"] for i in p["data"]["items"]},{"one","two"})

    def test_domain_whole_item_budget_never_skips_rows(self):
        for i in range(25):
            self.write("run.register",target_run_id="run"+str(i)+"x"*70,objective="Recorded objective")
        result=self.collect("run.list",{"limit":"100","max_bytes":"4096"})
        metadata=result["data"]["pagination"]
        self.assertTrue(metadata["complete"])
        rows=[r for p in result["data"]["pages"] for r in p["data"]["items"]]
        self.assertEqual({r["run_id"] for r in rows},{"run"+str(i)+"x"*70 for i in range(25)})
        self.assertGreater(len(result["data"]["pages"]),1)
        self.assertTrue(all(len(json.dumps(p,separators=(",",":"),ensure_ascii=False).encode())<=4096 for p in result["data"]["pages"]))

    def test_inbox_through_is_notification_bound_not_revision(self):
        def send(name):
            self.write("message.send",message_id=name,body=name,recipients=[{"kind":"actor","id":"b"}])
        send("one"); send("two")
        proxy = self.proxy("inbox.read",lambda:send("later"))
        params={"recipient":{"kind":"actor","id":"b"},"consumer_id":"reader","limit":"1"}
        result=self.collect("inbox.read",params,address=proxy.path)
        pages=result["data"]["pages"]
        self.assertEqual(sum(len(p["data"]["items"]) for p in pages),2)
        through=pages[0]["data"]["through"]
        self.assertTrue(all(r["params"].get("through")==through for r in proxy.requests[1:]))
        self.assertEqual(len(self.read("inbox.read",**dict(params,limit="100"))["data"]["items"]),3) # no implicit ack

    def test_feed_cursor_stops_at_original_capture(self):
        proxy=self.proxy("changes.read",lambda:self.write("ticket.create",ticket_id="later",title="Later"))
        result=self.collect("changes.read",{"source":"planning","after":"0","limit":"1","project_id":"p"},address=proxy.path)
        pages=result["data"]["pages"]
        self.assertTrue(result["data"]["pagination"]["complete"])
        self.assertEqual(len({p["data"]["through"] for p in pages}),1)
        self.assertFalse(pages[-1]["data"]["has_more"])
        for request in proxy.requests[1:]:
            self.assertNotIn("after",request["params"])
            self.assertEqual(request["params"]["project_id"],"p")
            self.assertEqual(request["params"]["source"],"planning")
            self.assertIn("cursor",request["params"])

    def test_opaque_digest_and_coordinator_keep_scopes(self):
        before=self.read("workspace.get")["meta"]["workspace_revision"]
        self.write("transaction.apply",operations=[{"method":"comment.add","params":{"comment_id":"decision"+str(i),"target":{"kind":"ticket","id":"a"},"kind":"decision","body":"Decision "+str(i)}} for i in range(5)])
        result=self.collect("activity.digest",{"scope":{"kind":"ticket","ticket_id":"a"},"after":before,"limit":"1"})
        pages=result["data"]["pages"]
        self.assertEqual(sum(len(p["data"]["entries"]) for p in pages),5)
        self.assertEqual(len({p["data"]["capture"]["lineage"] for p in pages}),1)
        self.assertTrue(result["data"]["pagination"]["complete"])
        result=self.collect("coordinator.overview",{"project_id":"p","kinds":["ready_work"],"limit":"1"})
        pages=result["data"]["pages"]
        self.assertEqual(sum(len(p["data"]["items"]) for p in pages),3)
        self.assertEqual(len({p["data"]["captured_now_unix_ms"] for p in pages}),1)

    def test_oversized_feed_stops_and_retains_cursor(self):
        base=self.read("changes.read",source="planning")
        ids=["target-"+str(i)+"-"+"x"*78 for i in range(32)]
        self.write("transaction.apply",operations=[{"method":"ticket.create","params":{"ticket_id":name,"title":str(i)}} for i,name in enumerate(ids)])
        result=self.collect("changes.read",{"source":"planning","cursor":base["data"]["cursor"],"max_bytes":"4096"},expected=1)
        metadata=result["data"]["pagination"]
        self.assertEqual(metadata["stop"],"needs_larger_budget")
        self.assertEqual(metadata["page_count"],"1")
        retry=metadata["retry_request"]
        self.assertEqual(retry["params"]["cursor"],result["data"]["pages"][0]["data"]["cursor"])
        self.write("ticket.create",ticket_id="after-capture",title="Later")
        params={k:v for k,v in retry["params"].items() if k!="workspace_id"}
        resumed=self.collect("changes.read",dict(params,max_bytes="1048576"))
        self.assertEqual(resumed["data"]["pages"][0]["data"]["through"],result["data"]["pages"][0]["data"]["through"])
        self.assertEqual(sum(len(p["data"]["items"]) for p in resumed["data"]["pages"]),1)
        self.assertTrue(result["data"]["pages"][0]["data"]["needs_larger_budget"])
        single = self.single("changes.read", {"source": "planning", "cursor": base["data"]["cursor"], "max_bytes": "4096"})
        local = single["meta"]["pagination"]
        self.assertEqual("needs_larger_budget", local["stop"])
        self.assertFalse(local["complete"])
        retry = local["retry_request"]
        self.assertEqual(single["data"]["cursor"], retry["params"]["cursor"])
        expanded = {**retry, "params": {**retry["params"], "max_bytes": "1048576"}}
        self.assertEqual(single["data"]["through"], self.follow(expanded)["result"]["data"]["through"])

    def test_history_head_and_payload_ranges(self):
        for name in ["s1","s2","s3"]: self.write("session.create",session_id=name,title=name)
        proxy=self.proxy("session.list",lambda:self.write("session.create",session_id="later",title="Later"))
        result=self.collect("session.list",{"limit":"1"},address=proxy.path)
        pages=result["data"]["pages"]
        self.assertEqual(sum(len(p["data"]["items"]) for p in pages),3)
        head=pages[0]["meta"]["history_capture"]["head"]
        self.assertTrue(all(r["params"].get("head")==head for r in proxy.requests[1:]))
        payload=b"exact\x00binary\xff"*1000
        self.write("session.append",session_id="s1",events=[{"client_id":"e1","role":"user","kind":"message","phase":"final","payload":{"kind":"inline","bytes_base64":base64.b64encode(payload).decode()}}])
        result=self.collect("history.payload",{"event_ref":{"session_id":"s1","sequence":"1"},"length":"1000"})
        self.assertEqual(b"".join(base64.b64decode(p["data"]["bytes_base64"]) for p in result["data"]["pages"]),payload)
        self.write("session.append",session_id="s1",events=[{"client_id":"e"+str(i),"role":"user","kind":"message","phase":"final","payload":{"kind":"inline","bytes_base64":"YQ=="}} for i in [2,3]])
        result=self.collect("history.read",{"session_id":"s1","direction":"before","anchor":"3","limit":"1"})
        self.assertEqual([e["event_ref"]["sequence"] for p in result["data"]["pages"] for e in p["data"]["items"]],["2","1"])


    def test_single_page_default_preserves_filters_and_raw_wire(self):
        params = {"project_id": "p", "status": "todo", "limit": "1", "max_bytes": "4096"}
        first = self.single("ticket.list", params)
        raw = self.read("ticket.list", **params)
        self.assertEqual(first["data"], raw["data"])
        self.assertNotIn("pagination", raw["meta"])
        metadata = first["meta"]["pagination"]
        self.assertFalse(metadata["complete"])
        self.assertEqual("current_revision_guard", metadata["consistency"])
        self.assertEqual(len(json.dumps(metadata, separators=(",", ":"), ensure_ascii=False).encode()), int(metadata["returned_bytes"]))
        self.assertEqual(first["meta"]["budget"], raw["meta"]["budget"])
        next_request = metadata["next_request"]
        for key, value in params.items():
            self.assertEqual(value, next_request["params"][key])
        self.assertEqual(first["meta"]["workspace_revision"], next_request["params"]["at_revision"])
        second = self.follow(next_request)["result"]
        self.assertNotIn("pagination", second["meta"])
        self.assertEqual("b", second["data"]["items"][0]["ticket_id"])
        self.write("ticket.create", ticket_id="late-single", title="Late", project_id="p")
        failed = self.follow(next_request, expected=1)
        self.assertEqual("Conflict", failed["error"]["data"]["kind"])
        self.assertNotIn("pagination", self.single("workspace.get")["meta"])

    def test_run_session_byte_fitting_preserves_exact_cli_continuation(self):
        self.write("run.register", target_run_id="links", objective="Paged links")
        names = ["s%03d_%s" % (i, "x" * 90) for i in range(50)]
        for name in names:
            self.write("session.create", session_id=name, title="Session", run_id="links")
        params = {"target_run_id": "links", "limit": "100", "max_bytes": "4096"}
        first = self.single("run.sessions", params)
        self.assertGreater(int(first["meta"]["budget"]["omitted_items"]), 0)
        self.assertEqual(["/data/session_ids"],
                         [detail["path"] for detail in first["meta"]["budget"]["details"]])
        continuation = first["meta"]["pagination"]["next_request"]
        self.assertIsNotNone(continuation)
        self.assertEqual(first["meta"]["history_capture"]["head"], continuation["params"]["head"])
        self.assertEqual(first["data"]["run_revision"], continuation["params"]["expected_run_revision"])
        second = self.follow(continuation)["result"]
        self.assertGreater(second["data"]["session_ids"][0], first["data"]["session_ids"][-1])
        collected = self.collect("run.sessions", params)
        self.assertTrue(collected["data"]["pagination"]["complete"])
        pages = collected["data"]["pages"]
        self.assertGreater(len(pages), 1)
        self.assertEqual(names, [name for page in pages for name in page["data"]["session_ids"]])
        self.assertTrue(all(len(json.dumps(page, sort_keys=True, separators=(",", ":")).encode()) <= 4096
                            for page in pages))

    def test_single_page_domain_guards_and_export_snapshot(self):
        for name in ["run-one", "run-two"]:
            self.write("run.register", target_run_id=name, objective="Recorded")
        first = self.single("run.list", {"limit": "1"})
        metadata = first["meta"]["pagination"]
        self.assertEqual({"query_revision": first["meta"]["query_revision"], "query_scope": "runs", "head": first["meta"]["history_capture"]["head"]}, metadata["capture"])
        self.assertEqual(first["meta"]["query_revision"], metadata["next_request"]["params"]["expected_revision"])
        self.assertEqual(1, len(self.follow(metadata["next_request"])["result"]["data"]["items"]))
        asset = self.write("resource.put_text", resource_id="schema", expected_revision="0", title="Schema", text='{"type":"object"}')
        version = asset["data"]["version"]
        for name in ["contract-one", "contract-two"]:
            self.write("contract.put", contract_id=name, expected_revision="0", schema_version="1", schema={"resource_id": "schema", "revision": version["revision"], "digest": version["digest"]}, required_inputs=[], required_outputs=[])
        first = self.single("contract.list", {"limit": "1"})
        metadata = first["meta"]["pagination"]
        self.assertEqual("evidence", metadata["capture"]["query_scope"])
        self.assertEqual(first["meta"]["query_revision"], metadata["next_request"]["params"]["revision"])
        self.assertEqual(1, len(self.follow(metadata["next_request"])["result"]["data"]["items"]))
        jobs = [self.write("workspace.export", destination=str(self.root / ("export-" + str(i))))["data"] for i in range(2)]
        # Export snapshots hash full job records, including asynchronous status.
        # Observe terminal jobs before asserting an unchanged listing capture.
        for job in jobs:
            self.assertEqual("running", job["status"])
            deadline = time.monotonic() + 10
            while True:
                current = json.loads(self.cli("call", self.socket, "export.get", json.dumps({"job_id": job["job_id"]})).stdout)["result"]["data"]
                if current["status"] != "running":
                    self.assertEqual("completed", current["status"], current)
                    break
                self.assertLess(time.monotonic(), deadline, current)
                time.sleep(.01)
        first = self.single("export.list", {"limit": "1"}, workspace=False)
        metadata = first["meta"]["pagination"]
        self.assertEqual("snapshot_guard", metadata["consistency"])
        self.assertEqual(first["meta"]["snapshot"], metadata["next_request"]["params"]["at_snapshot"])
        self.assertEqual(1, len(self.follow(metadata["next_request"])["result"]["data"]["items"]))
        self.write("workspace.export", destination=str(self.root / "export-later"))
        stale = self.follow(metadata["next_request"], expected=1)
        self.assertEqual("Conflict", stale["error"]["data"]["kind"])

    def test_page_zero_domain_capture_retries_conflict_after_mutation(self):
        # Evidence fits whole rows and advertises item omissions. A client total
        # bound can retain the exact captured page-zero request without the page.
        version = self.write("resource.put_text", resource_id="retry-schema", expected_revision="0", title="Schema", text='{"type":"object"}')["data"]["version"]
        contract = dict(expected_revision="0", schema_version="1", schema={"resource_id": "retry-schema", "revision": version["revision"], "digest": version["digest"]}, required_inputs=[], required_outputs=[])
        for i in range(20):
            self.write("contract.put", contract_id="retry-contract-%02d" % i, **contract)
        captured = self.collect("contract.list", {"limit": "100", "max_bytes": "4096"}, options=["--total-bytes", "4096"], expected=1)
        metadata = captured["data"]["pagination"]
        self.assertEqual("byte_limit", metadata["stop"])
        self.assertEqual([], captured["data"]["pages"])
        retry = metadata["next_request"]
        self.assertEqual("0", retry["params"].get("offset", "0"))
        original = self.follow(retry)["result"]
        self.assertGreater(int(original["meta"]["budget"]["omitted_items"]), 0)
        self.assertEqual(metadata["capture"]["query_revision"], original["meta"]["query_revision"])
        self.write("contract.put", contract_id="retry-contract-later", **contract)
        self.assertEqual("Conflict", self.follow(retry, expected=1)["error"]["data"]["kind"])

        # Communication's nested delivery omissions produce a direct page-zero retry.
        recipients = [{"kind": "actor", "id": "recipient-%02d-" % i + "x" * 70} for i in range(40)]
        self.write("request.ask", request_id="guarded-request", title="Question", body="Captured body", resolver_id="a", recipients=recipients)
        first = self.single("request.list", {"max_bytes": "4096"})
        metadata = first["meta"]["pagination"]
        self.assertEqual("server_item_omissions", metadata["stop"])
        retry = metadata["retry_request"]
        self.assertEqual("0", retry["params"].get("offset", "0"))
        self.assertEqual(first["meta"]["query_revision"], retry["params"]["revision"])
        self.assertEqual(first["data"], self.follow(retry)["result"]["data"])
        self.write("board.put", board_id="retry-board", expected_revision="0", scope={"kind": "workspace"}, title="Changed communication")
        self.assertEqual("Conflict", self.follow(retry, expected=1)["error"]["data"]["kind"])
        for method in ["request.list", "contract.list"]:
            response = json.loads(self.cli("call", self.socket, method, json.dumps({"workspace_id": "w", "offset": "1"}), expected=1).stdout)
            self.assertEqual("Invalid_argument", response["error"]["data"]["kind"])

    def test_single_page_immutable_audit_resume_inbox_and_history(self):
        before = self.read("workspace.get")["meta"]["workspace_revision"]
        self.write("transaction.apply", operations=[{"method": "comment.add", "params": {"comment_id": "single-decision-" + str(i), "target": {"kind": "ticket", "id": "a"}, "kind": "decision", "body": "Decision " + str(i)}} for i in range(4)])
        feed = self.single("changes.read", {"source": "planning", "after": "0", "limit": "1"})
        self.assertEqual("planning", feed["meta"]["pagination"]["capture"]["source"])
        self.assertTrue(self.follow(feed["meta"]["pagination"]["next_request"])["result"]["data"]["items"])
        params = {"after": before, "target": {"kind": "ticket", "ticket_id": "a"}, "actor_id": "a", "limit": "1", "max_bytes": "4096"}
        first = self.single("activity.read", params)
        metadata = first["meta"]["pagination"]
        self.assertEqual({"through": first["data"]["through"], "lineage": first["data"]["lineage"]}, metadata["capture"])
        next_request = metadata["next_request"]
        self.assertNotIn("after", next_request["params"])
        self.assertEqual(params["target"], next_request["params"]["target"])
        self.assertEqual("a", next_request["params"]["actor_id"])
        self.write("comment.add", comment_id="outside-single-capture", target={"kind": "ticket", "id": "a"}, body="Later")
        second = self.follow(next_request)["result"]
        self.assertEqual(first["data"]["through"], second["data"]["through"])
        self.assertEqual("1", second["data"]["items"][0]["change_index"])
        resume = self.single("ticket.resume", {"ticket_id": "a", "change_limit": "1"})
        continuation = resume["meta"]["pagination"]["next_request"]
        self.assertEqual("activity.digest", continuation["method"])
        self.assertEqual({"kind": "ticket", "ticket_id": "a"}, continuation["params"]["scope"])
        self.assertNotIn("ticket_id", continuation["params"])
        self.assertTrue(self.follow(continuation)["result"]["data"]["entries"])
        for name in ["notice-one", "notice-two"]:
            self.write("message.send", message_id=name, body=name, recipients=[{"kind": "actor", "id": "reader"}])
        first = self.single("inbox.read", {"recipient": {"kind": "actor", "id": "reader"}, "consumer_id": "reader", "limit": "1"})
        continuation = first["meta"]["pagination"]["next_request"]
        self.assertEqual(first["data"]["through"], continuation["params"]["through"])
        self.assertEqual(1, len(self.follow(continuation)["result"]["data"]["items"]))
        for name in ["single-session-one", "single-session-two"]:
            self.write("session.create", session_id=name, title=name)
        first = self.single("session.list", {"limit": "1"})
        continuation = first["meta"]["pagination"]["next_request"]
        self.assertEqual(first["meta"]["history_capture"]["head"], continuation["params"]["head"])
        self.write("session.create", session_id="session-outside-capture", title="Later")
        second = self.follow(continuation)["result"]
        self.assertEqual(first["meta"]["history_capture"]["head"], second["meta"]["history_capture"]["head"])
        self.assertEqual(1, len(second["data"]["items"]))
        self.write("session.append", session_id="single-session-one", events=[{"client_id": "around", "role": "user", "kind": "message", "phase": "final", "payload": {"kind": "inline", "bytes_base64": "YQ=="}}])
        around = self.single("history.read", {"session_id": "single-session-one", "direction": "around", "anchor": "1", "limit": "1"})
        self.assertNotIn("pagination", around["meta"])
        feed = self.single("changes.read", {"source": "history", "after": "0", "limit": "1"})
        self.assertEqual("history", feed["meta"]["pagination"]["capture"]["source"])
        self.assertEqual("history", self.follow(feed["meta"]["pagination"]["next_request"])["result"]["data"]["source"])

    def test_single_page_current_cursors_keep_capture_and_filter(self):
        self.seed_current_usage()
        for method, params in [("usage.aggregate", {"group_by": "ticket", "project_id": "p", "actor_id": "a", "run_id": "usage-run", "limit": "1"}), ("actor.overview", {"project_id": "p", "actor_id": "a", "run_id": "usage-run", "kinds": ["claim", "attempt"], "limit": "1"})]:
            first = self.single(method, params)
            metadata = first["meta"]["pagination"]
            self.assertEqual("current_revision_cursor", metadata["consistency"])
            continuation = metadata["next_request"]
            for key, value in params.items():
                self.assertEqual(value, continuation["params"][key])
            second = self.follow(continuation)["result"]
            self.assertEqual(first["meta"]["workspace_revision"], second["meta"]["workspace_revision"])
            if method == "actor.overview":
                self.assertEqual(first["data"]["observed_unix_ms"], second["data"]["observed_unix_ms"])

    def seed_current_usage(self, metric_batches=1):
        self.write("run.register",target_run_id="usage-run",objective="Caller-reported usage")
        for ticket in ["a","b","d"]:
            attempt="usage-"+ticket
            self.write("ticket.start",ticket_id=ticket,run_id="usage-run",attempt_id=attempt)
            for batch in range(metric_batches):
                self.write("usage.report",usage_id=attempt+"-"+str(batch),scope={"kind":"attempt","attempt_id":attempt},reported_actor_id="a",tokens="3",elapsed_ms="5",metrics=[{"name":"metric-%02d"%(batch*16+i),"unit":"count","value":"1"} for i in range(16)],provenance="Caller report",timestamp="2026-11-03T00:00:00Z")

    def test_usage_current_capture_filters_saved_resume_and_whole_row_budget(self):
        self.seed_current_usage(metric_batches=2)
        revision=self.read("workspace.get")["meta"]["workspace_revision"]
        selectors={"project_id":"p","run_id":"usage-run","actor_id":"a","group_by":"ticket","at_revision":revision}
        whole=self.read("usage.aggregate",**selectors,limit="100")["data"]
        first=self.collect("usage.aggregate",dict(selectors,limit="1",max_bytes="4096"),options=["--page-limit","1"],expected=1)
        metadata=first["data"]["pagination"]
        self.assertEqual(metadata["consistency"],"current_revision_cursor")
        self.assertEqual(metadata["capture"],{"workspace_revision":revision})
        self.assertFalse(metadata["complete"])
        continuation=metadata["next_request"]
        for key,value in selectors.items():self.assertEqual(continuation["params"][key],value)
        saved=self.root/"usage-next.json"
        saved.write_text(json.dumps(continuation))
        frozen=saved.read_bytes()
        saved_page=json.loads(self.cli("retry",self.socket,saved).stdout)["result"]
        rest=self.collect("usage.aggregate",{k:v for k,v in continuation["params"].items() if k!="workspace_id"})
        self.assertEqual(rest["data"]["pages"][0],saved_page)
        self.assertEqual(saved.read_bytes(),frozen)
        rows=[row for page in first["data"]["pages"]+rest["data"]["pages"] for row in page["data"]["items"]]
        self.assertEqual(rows,whole["items"])
        self.assertEqual({row["group"]["ticket_id"] for row in rows},{"a","b"})
        self.assertTrue(all(page["data"]["totals"]==whole["totals"] for page in rest["data"]["pages"]))
        bounded=self.collect("usage.aggregate",dict(selectors,limit="100",max_bytes="4096"))
        pages=bounded["data"]["pages"]
        self.assertEqual([row for page in pages for row in page["data"]["items"]],whole["items"])
        self.assertTrue(bounded["data"]["pagination"]["complete"])
        self.assertTrue(any(int(page["meta"]["budget"]["omitted_items"])>0 for page in pages))
        self.assertTrue(all(len(json.dumps(page,separators=(",",":"),ensure_ascii=False).encode())<=4096 for page in pages))
        partial=self.collect("usage.aggregate",dict(selectors,limit="100",max_bytes="4096"),options=["--total-bytes","12000"],expected=1)
        self.assertEqual(partial["data"]["pagination"]["stop"],"byte_limit")
        self.assertLessEqual(len(json.dumps(partial,separators=(",",":"),ensure_ascii=False).encode()),12000)
        next_request=partial["data"]["pagination"]["next_request"]
        continued=self.collect("usage.aggregate",{k:v for k,v in next_request["params"].items() if k!="workspace_id"})
        self.assertEqual([row for page in partial["data"]["pages"]+continued["data"]["pages"] for row in page["data"]["items"]],whole["items"])

    def test_actor_current_capture_selectors_clock_resume_and_no_ack(self):
        self.write("run.register",target_run_id="owned-run",objective="Ownership")
        self.write("run.register",target_run_id="other-run",objective="Other")
        for ticket in ["a","b","d"]:
            self.write("ticket.start",ticket_id=ticket,run_id="owned-run",attempt_id="owned-"+ticket)
        self.write("ticket.start",ticket_id="c",run_id="other-run",attempt_id="other")
        self.write("reservation.acquire",run_id="owned-run",target_run_id="owned-run",requests=[{"reservation_id":"named-%02d"%i,"mode":"exclusive"} for i in range(25)])
        self.write("message.send",message_id="unread",ticket_id="a",body="Unread remains unread",recipients=[{"kind":"actor","id":"a"}])
        selectors={"actor_id":"a","run_id":"owned-run","project_id":"p","consumer_id":"observer","kinds":["claim","attempt","named_reservation","notification"]}
        whole=self.read("actor.overview",**selectors,limit="100")["data"]
        first=self.collect("actor.overview",dict(selectors,limit="100",max_bytes="4096"),options=["--page-limit","1"],expected=1)
        metadata=first["data"]["pagination"]
        self.assertEqual(metadata["consistency"],"current_revision_cursor")
        continuation=metadata["next_request"]
        for key,value in selectors.items():self.assertEqual(continuation["params"][key],value)
        rest=self.collect("actor.overview",{k:v for k,v in continuation["params"].items() if k!="workspace_id"})
        pages=first["data"]["pages"]+rest["data"]["pages"]
        self.assertEqual([row for page in pages for row in page["data"]["items"]],whole["items"])
        self.assertTrue(rest["data"]["pagination"]["complete"])
        self.assertEqual(len({page["data"]["observed_unix_ms"] for page in pages}),1)
        self.assertEqual(metadata["capture"]["observed_unix_ms"],pages[0]["data"]["observed_unix_ms"])
        self.assertEqual({row["ticket_id"] for row in whole["items"] if row["kind"]=="claim"},{"a","b"})
        self.assertTrue(any(int(page["meta"]["budget"]["omitted_items"])>0 for page in pages))
        self.assertTrue(self.read("inbox.read",recipient={"kind":"actor","id":"a"},consumer_id="observer")["data"]["items"])

    def test_current_cursor_conflicts_preserve_exact_errors_without_rescan(self):
        self.seed_current_usage()
        for method,params in [("usage.aggregate",{"group_by":"ticket","project_id":"p","actor_id":"a","run_id":"usage-run","limit":"1"}),("actor.overview",{"actor_id":"a","run_id":"usage-run","project_id":"p","kinds":["claim","attempt"],"limit":"1"})]:
            with self.subTest(method=method):
                proxy=Proxy(self.root/("proxy-"+method),self.socket,method,lambda:self.write("ticket.create",ticket_id="later-"+method.replace(".","-"),title="Capture changed"))
                self.addCleanup(proxy.close)
                result=self.collect(method,params,expected=1,address=proxy.path)
                metadata=result["data"]["pagination"]
                self.assertEqual(metadata["stop"],"error")
                self.assertEqual(metadata["problem"]["kind"],"Conflict")
                self.assertEqual(metadata["problem"],proxy.responses[1]["error"]["data"])
                self.assertEqual(len(proxy.requests),2)
                self.assertEqual(len(result["data"]["pages"]),1)
                for key,value in params.items():self.assertEqual(proxy.requests[1]["params"][key],value)
                self.assertIn("cursor",metadata["retry_request"]["params"])
                if method=="usage.aggregate":self.assertEqual(proxy.requests[1]["params"]["at_revision"],result["data"]["pages"][0]["meta"]["workspace_revision"])

    def test_actor_oversized_row_retains_current_retry_and_attention_stays_manual(self):
        recipients=[{"kind":"actor","id":"a"}]+[{"kind":"actor","id":"recipient-%02d-"%i+"x"*70} for i in range(40)]
        self.write("request.ask",request_id="large-request",title="Many actual recipients",body="Recorded question",resolver_id="a",recipients=recipients)
        params={"actor_id":"a","kinds":["request"],"max_bytes":"4096"}
        result=self.collect("actor.overview",params,expected=1)
        metadata=result["data"]["pagination"]
        self.assertEqual(metadata["stop"],"needs_larger_budget")
        retry=metadata["retry_request"]
        self.assertEqual(retry["params"]["cursor"],result["data"]["pages"][0]["data"]["cursor"])
        resumed=self.collect("actor.overview",{**{k:v for k,v in retry["params"].items() if k!="workspace_id"},"max_bytes":"65536"})
        self.assertTrue(resumed["data"]["pagination"]["complete"])
        self.assertEqual(resumed["data"]["pagination"]["capture"],metadata["capture"])
        self.assertEqual(len(resumed["data"]["pages"][0]["data"]["items"]),1)
        rejected=self.cli("request",self.root/"absent-socket","attention.read","--workspace-id","w","--paginate",expected=1)
        self.assertIn(b"declared read collections",rejected.stdout)
        self.assertNotIn(b"cannot connect",rejected.stdout)

    def test_server_omissions_total_bound_and_offline_rejection(self):
        self.write("ticket.create",ticket_id="large",project_id="p",title="Large",description="x"*60000)
        result=self.collect("ticket.list",{"text":"Large","max_bytes":"4096"},expected=1)
        self.assertEqual(result["data"]["pagination"]["stop"],"server_field_omissions")
        single = self.single("ticket.list", {"text": "Large", "max_bytes": "4096"})
        local = single["meta"]["pagination"]
        self.assertEqual("server_field_omissions", local["stop"])
        retry = local["retry_request"]
        self.assertEqual("Large", retry["params"]["text"])
        self.assertEqual(single["meta"]["workspace_revision"], retry["params"]["at_revision"])
        expanded = {**retry, "params": {**retry["params"], "max_bytes": "1048576"}}
        self.assertEqual("x" * 60000, self.follow(expanded)["result"]["data"]["items"][0]["description"])
        result=self.collect("ticket.list",{"project_id":"p","limit":"1"},options=["--total-bytes","4096"],expected=1)
        metadata=result["data"]["pagination"]
        self.assertEqual(metadata["stop"],"byte_limit")
        self.assertLessEqual(len(json.dumps(result,separators=(",",":"),ensure_ascii=False).encode()),4096)
        self.assertEqual(str(len(json.dumps(result,separators=(",",":"),ensure_ascii=False).encode())),metadata["returned_bytes"])
        path=self.root/"no-journal.json"
        self.cli("request",self.root/"absent","ticket.create","--workspace-id","w","--actor-id","a","--ticket-id","forbidden","--title","No","--paginate","--save-request",path,expected=1)
        self.assertFalse(path.exists())
        # A first opaque page cannot be thrown away while claiming a captured continuation.
        rejected=self.cli("request",self.root/"absent","changes.read","--workspace-id","w","--source","planning","--paginate","--total-bytes","4096",expected=1)
        self.assertIn(b"initial opaque-cursor",rejected.stdout)
        self.assertNotIn(b"cannot connect",rejected.stdout)
        for method in ["inbox.wait","ticket.context"]:
            self.cli("request",self.root/"absent",method,"--paginate","--workspace-id","w",expected=1)
        self.assertIn(b"pagination [local read helper]",self.cli("--context",self.root/"absent-context","help","pagination").stdout)
        self.assertIn(b"ticket.list",self.cli("--context",self.root/"absent-context","ticket","list","--paginate","--help").stdout)


if __name__=="__main__": unittest.main()
