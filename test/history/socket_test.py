"""Canonical History API through a real daemon, including durable restart."""
import base64
import hashlib
import importlib.util
import json
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import time
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from daemon_ready import is_listening

EXE = Path(sys.argv.pop(1)).resolve()
ADAPTER = Path(__file__).resolve().parents[2] / "skills/workgraph/scripts/history-adapter.py"
spec = importlib.util.spec_from_file_location("history_adapter", ADAPTER)
adapter = importlib.util.module_from_spec(spec)
spec.loader.exec_module(adapter)


class HistorySocketTest(unittest.TestCase):
    def test_cli_validates_buffered_append_acknowledgements(self):
        session = "conversation"
        request = {
            "jsonrpc": "2.0", "workgraph_api": "0.7", "id": "buffered-retry",
            "method": "session.append", "params": {
                "workspace_id": "history", "actor_id": "agent", "mutation_id": "append",
                "session_id": session, "events": [{
                    "client_id": "source", "role": "user", "kind": "message",
                    "phase": "completed", "provenance": {},
                    "payload": {"kind": "inline", "bytes_base64": "dGVzdA=="},
                }],
            },
        }
        event = {"session_id": session, "sequence": "1"}
        pending = {"session_id": session}
        receipt = dict(pending, through="1", events=[event])
        cases = [
            ("pending", {"durable": False}, pending, True),
            ("durable", {"durable": True}, receipt, True),
            ("pending with receipt fields", {"durable": False}, receipt, False),
            ("durable without receipt fields", {"durable": True}, pending, False),
            ("durable without watermark", {"durable": True}, dict(pending, events=[event]), False),
            ("missing durability", {}, receipt, False),
            ("wrong session", {"durable": True}, dict(receipt, session_id="other"), False),
            ("wrong event count", {"durable": True}, dict(receipt, events=[]), False),
            ("wrong event session", {"durable": True},
             dict(receipt, events=[dict(event, session_id="other")]), False),
            ("event beyond watermark", {"durable": True}, dict(receipt, through="0"), False),
        ]
        with tempfile.TemporaryDirectory(prefix="wg-append-ack-", dir="/tmp") as temporary:
            directory = Path(temporary)
            address = directory / "socket"
            saved = directory / "append.json"
            saved.write_text(adapter.canonical(request))
            with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
                listener.bind(str(address))
                listener.listen()
                listener.settimeout(5)
                for case, meta, data, valid in cases:
                    response = {"jsonrpc": "2.0", "id": request["id"],
                                "result": {"data": data, "meta": meta}}
                    wire = adapter.canonical(response).encode()
                    with self.subTest(case=case), subprocess.Popen(
                        [str(EXE), "retry", str(address), str(saved), "--timeout", "3"],
                        stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                    ) as process:
                        connection, _ = listener.accept()
                        with connection, connection.makefile("rb") as incoming:
                            connection.settimeout(5)
                            size, = struct.unpack(">I", incoming.read(4))
                            self.assertEqual(json.loads(incoming.read(size)), request)
                            connection.sendall(struct.pack(">I", len(wire)) + wire)
                        stdout, stderr = process.communicate(timeout=5)
                        if valid:
                            self.assertEqual(process.returncode, 0, stderr)
                            self.assertEqual(json.loads(stdout), response)
                        else:
                            self.assertEqual(process.returncode, 1, stderr)
                            self.assertEqual(json.loads(stdout)["error"]["data"]["kind"],
                                             "Outcome_unknown")

    def test_canonical_history_retries_captures_and_bytes_survive_restart(self):
        with tempfile.TemporaryDirectory(prefix="wg-history-", dir="/tmp") as temporary:
            directory = Path(temporary)
            address = directory / "socket"
            with (directory / "daemon.log").open("w+") as log:
                daemon = None

                def start(*flags):
                    process = subprocess.Popen(
                        [str(EXE), "serve", str(directory / "registry"), str(address), *flags],
                        stdout=log, stderr=subprocess.STDOUT)
                    deadline = time.monotonic() + 10
                    while not is_listening(address):
                        if process.poll() is not None:
                            log.seek(0)
                            self.fail(log.read())
                        if time.monotonic() >= deadline:
                            self.fail("daemon startup timed out")
                        time.sleep(.01)
                    return process

                def call(method, **params):
                    return adapter.Workgraph(address).call(method, params)

                def mutate(method, mutation, **params):
                    result = call(method, workspace_id="history", actor_id="agent",
                                  mutation_id=mutation, **params)
                    self.assertIs(result["meta"]["durable"], True)
                    self.assertNotIn("workspace_revision", result["meta"])
                    return result

                def read(method, **params):
                    result = call(method, workspace_id="history", **params)
                    self.assertIn("history_capture", result["meta"])
                    self.assertNotIn("workspace_revision", result["meta"])
                    return result

                def rejected(method, expected, **params):
                    with self.assertRaises(RuntimeError) as error:
                        call(method, workspace_id="history", **params)
                    self.assertEqual(json.loads(str(error.exception))["data"]["kind"], expected)

                def export_workspace(mutation_id, destination):
                    job = call("workspace.export", workspace_id="history", actor_id="agent",
                               mutation_id=mutation_id, destination=str(destination))["data"]
                    deadline = time.monotonic() + 10
                    while True:
                        status = call("export.get", job_id=job["job_id"])["data"]
                        if status["status"] == "completed":
                            break
                        self.assertNotIn(status["status"], ["failed", "canceled"], status)
                        self.assertLess(time.monotonic(), deadline)
                        time.sleep(.01)
                    self.assertTrue(call("export.verify", directory=str(destination))["data"]["verified"])
                    return json.loads((destination / "manifest.json").read_text())

                try:
                    daemon = start("--history-durability", "durable")
                    call("workspace.create", workspace_id="history", actor_id="agent",
                         mutation_id="workspace", name="History", root=str(directory / "workspace"))
                    planning_before = call("changes.read", workspace_id="history")
                    create_params = dict(session_id="conversation", title="Conversation")
                    created = mutate("session.create", "create", **create_params)
                    created_at = created["data"]["session"]["created_at_unix_ms"]
                    self.assertIsNotNone(created_at)
                    self.assertGreaterEqual(int(created_at), 0)
                    self.assertIsNone(created["data"]["session"]["last_event_at_unix_ms"])
                    payload = b"\xff\x00" * 4500 + b"tail"
                    text = b"needle in the retained text"
                    event = dict(client_id="source", role="user", kind="message", phase="completed",
                                 provenance={"literal": "$unresolved"},
                                 payload={"kind": "inline", "bytes_base64": base64.b64encode(payload).decode()},
                                 searchable_text={"kind": "inline", "bytes_base64": base64.b64encode(text).decode()})
                    append_params = dict(session_id="conversation", events=[event])
                    appended = mutate("session.append", "append", **append_params)
                    first_session = read("session.get", session_id="conversation")["data"]["session"]
                    self.assertEqual(first_session["created_at_unix_ms"], created_at)
                    self.assertIsNotNone(first_session["last_event_at_unix_ms"])
                    self.assertGreaterEqual(int(first_session["last_event_at_unix_ms"]), 0)
                    self.assertEqual(appended, mutate("session.append", "append", **append_params))
                    self.assertEqual(appended["data"], mutate("session.append", "deduplicate", **append_params)["data"])
                    rejected("session.append", "Idempotency_conflict", actor_id="agent", mutation_id="append",
                             **append_params, run_id="different")
                    self.assertEqual(read("session.get", session_id="conversation")["data"]["session"],
                                     first_session)
                    event_ref = appended["data"]["events"][0]
                    metadata = read("history.get", event_ref=event_ref)
                    capture = metadata["meta"]["history_capture"]
                    head = capture["head"]
                    self.assertEqual(metadata["data"]["event_ref"], event_ref)
                    self.assertEqual(metadata["data"]["event"]["payload"]["kind"], "blob")
                    self.assertEqual(metadata["data"]["event"]["provenance"], {"literal": "$unresolved"})
                    session = read("session.get", session_id="conversation", head=head)
                    self.assertEqual(session["data"]["session"]["actor_id"], "agent")
                    self.assertEqual(session["data"]["through"], "1")
                    empty = read("session.list", head=None)
                    self.assertEqual(empty["data"]["items"], [])
                    later = dict(event, client_id="later")
                    mutate("session.append", "later", session_id="conversation", events=[later])
                    page = read("history.read", session_id="conversation", direction="after", head=head)
                    self.assertEqual(page["data"]["through"], "1")
                    self.assertEqual(len(page["data"]["items"]), 1)
                    hits = read("history.search", text="needle", head=head)
                    self.assertIs(hits["data"]["index_complete"], True)
                    self.assertEqual([hit["event_ref"] for hit in hits["data"]["items"]], [event_ref])
                    self.assertIsNone(hits["data"]["next"])
                    after = read("history.search", text="needle", head=head, after_event=event_ref)
                    self.assertEqual(after["data"]["items"], [])
                    self.assertIsNone(after["data"]["next"])
                    batch = read("history.payloads", event_refs=[event_ref, event_ref],
                                 head=head, length="262144", max_bytes="4096")
                    self.assertLessEqual(len(adapter.canonical(batch).encode()), 4096)
                    self.assertEqual(batch["meta"]["history_capture"], capture)
                    self.assertEqual([item["event_ref"] for item in batch["data"]["items"]],
                                     [event_ref, event_ref])
                    for item in batch["data"]["items"]:
                        first = item["payload"]
                        prefix = base64.b64decode(first["bytes_base64"], validate=True)
                        self.assertEqual(prefix, payload[:len(prefix)])
                        self.assertEqual(int(first["next_offset"]), len(prefix))
                        self.assertIs(first["has_more"], True)
                        rest = read("history.payload", event_ref=item["event_ref"],
                                    head=head, offset=first["next_offset"], length="262144")
                        self.assertEqual(prefix + base64.b64decode(rest["data"]["bytes_base64"]), payload)
                    rejected("history.payloads", "Invalid_argument", event_refs=[])
                    rejected("history.get", "Invalid_argument", ref=event_ref)
                    rejected("history.payload", "Invalid_argument", event_ref=event_ref, part="payload")
                    rejected("history.search", "Invalid_argument", text="needle", after=event_ref)

                    recovered = bytearray()
                    chunks = 0
                    while True:
                        chunk = read("history.payload", event_ref=event_ref, head=head,
                                     offset=str(len(recovered)), length="262144", max_bytes="4096")
                        self.assertLessEqual(len(adapter.canonical(chunk).encode()), 4096)
                        self.assertEqual(chunk["meta"]["history_capture"], capture)
                        recovered.extend(base64.b64decode(chunk["data"]["bytes_base64"], validate=True))
                        self.assertEqual(int(chunk["data"]["next_offset"]), len(recovered))
                        chunks += 1
                        if not chunk["data"]["has_more"]:
                            self.assertEqual(chunk["data"]["blob"]["digest"], hashlib.sha256(recovered).hexdigest())
                            self.assertEqual(int(chunk["data"]["total_bytes"]), len(payload))
                            break
                        self.assertLess(chunks, 10)
                    self.assertEqual(bytes(recovered), payload)
                    self.assertGreater(chunks, 1)
                    searchable = read("history.payload", event_ref=event_ref, head=head,
                                      part={"kind": "searchable_text"})
                    self.assertEqual(base64.b64decode(searchable["data"]["bytes_base64"]), text)
                    archived = mutate("session.archive", "archive", session_id="conversation")
                    self.assertIs(archived["data"]["session"]["archived"], True)
                    self.assertEqual(read("session.list")["data"]["items"], [])
                    listed = read("session.list", include_archived=True)["data"]["items"]
                    self.assertEqual(len(listed), 1)
                    self.assertIs(listed[0]["archived"], True)
                    rejected("session.append", "Conflict", actor_id="agent", mutation_id="archived-append",
                             session_id="conversation", events=[dict(event, client_id="forbidden")])
                    self.assertEqual(created, mutate("session.create", "create", **create_params))
                    self.assertEqual(call("changes.read", workspace_id="history"), planning_before)
                    call("daemon.shutdown")
                    self.assertEqual(daemon.wait(timeout=10), 0)
                    daemon = start("--history-durability", "durable")
                    self.assertEqual(created, mutate("session.create", "create", **create_params))
                    self.assertEqual(appended, mutate("session.append", "append", **append_params))
                    self.assertEqual(archived, mutate("session.archive", "archive", session_id="conversation"))
                    old = read("history.read", session_id="conversation", direction="after", head=head)
                    self.assertEqual(old, page)
                    self.assertIs(read("session.get", session_id="conversation")["data"]["session"]["archived"], True)
                    # Readable views and exact bytes share one verified capture.
                    # Adversarial session names must not collide with page filenames.
                    mutate("session.create", "page-named-session", session_id="conversation-page-1",
                           title="Page-like session name")
                    destination = directory / "readable-export"
                    manifest = export_workspace("export", destination)
                    index = destination / "history/conversation/index.md"
                    page_file = index.parent / "page-1.md"
                    readable = page_file.read_text()
                    self.assertIn(text.decode(), readable)
                    self.assertIn("## Event 2", readable)
                    self.assertIn("[Events 1–2](page-1.md)", index.read_text())
                    self.assertTrue((destination / "history/conversation-page-1/index.md").is_file())
                    payload_path = page_file.parent / ("../../portable/blobs/" + hashlib.sha256(payload).hexdigest())
                    self.assertEqual(payload_path.read_bytes(), payload)
                    for name in ["history/conversation/index.md", "history/conversation/page-1.md"]:
                        self.assertEqual(manifest["files"][name],
                                         hashlib.sha256((destination / name).read_bytes()).hexdigest())
                    call("workspace.unregister", workspace_id="history", actor_id="agent", mutation_id="unregister")
                    call("workspace.restore", actor_id="agent", mutation_id="restore",
                         directory=str(destination), root=str(directory / "restored"))
                    call("workspace.open", workspace_id="history", actor_id="agent", mutation_id="open")
                    restored_payload = read("history.payload", event_ref=event_ref, head=head, length="262144")
                    self.assertEqual(base64.b64decode(restored_payload["data"]["bytes_base64"]), payload)
                    self.assertEqual(read("history.read", session_id="conversation", direction="after", head=head), old)
                    self.assertEqual(appended, mutate("session.append", "append", **append_params))
                    self.assertEqual(call("changes.read", workspace_id="history"), planning_before)

                    rejected("session.append", "Invalid_argument", actor_id="agent", mutation_id="forbidden-mode", durability="buffered", **append_params)
                    call("daemon.shutdown")
                    self.assertEqual(daemon.wait(timeout=10), 0)
                    daemon = start()
                    self.assertEqual(appended, mutate("session.append", "append", **append_params))

                    def buffered_append(mutation, session, client_id):
                        return call("session.append", workspace_id="history", actor_id="agent",
                                    mutation_id=mutation, session_id=session,
                                    events=[dict(event, client_id=client_id)])

                    for session in ["buffer-one", "buffer-two"]:
                        mutate("session.create", f"create-{session}", session_id=session, title=session)
                    saved = directory / "buffered-append.json"
                    request_bytes = adapter.canonical({
                        "jsonrpc": "2.0", "workgraph_api": "0.7", "id": "buffer",
                        "method": "session.append", "params": {
                            "workspace_id": "history", "actor_id": "agent",
                            "mutation_id": "append-buffer-one",
                            "session_id": "buffer-one",
                            "events": [dict(event, client_id="buffered-event")],
                        },
                    })
                    saved.write_text(request_bytes)
                    cli = subprocess.run([str(EXE), "retry", str(address), str(saved)],
                                         capture_output=True, text=True, timeout=10)
                    self.assertEqual(cli.returncode, 0, cli.stderr)
                    first = json.loads(cli.stdout)["result"]
                    self.assertEqual(saved.read_text(), request_bytes)
                    second = buffered_append("append-buffer-two", "buffer-two", "buffered-event")
                    for session, accepted in [("buffer-one", first), ("buffer-two", second)]:
                        self.assertIs(accepted["meta"]["durable"], False)
                        self.assertEqual(accepted["data"], {"session_id": session})

                    deadline = time.monotonic() + 5
                    while read("session.get", session_id="buffer-two")["data"]["through"] != "1":
                        self.assertLess(time.monotonic(), deadline, "buffered history did not publish")
                        time.sleep(.005)
                    durable = buffered_append("append-buffer-two", "buffer-two", "buffered-event")
                    self.assertIs(durable["meta"]["durable"], True)
                    self.assertEqual(durable["data"]["events"], [
                        {"session_id": "buffer-two", "sequence": "1"}])

                    accepted = buffered_append("close-barrier", "buffer-one", "second")
                    self.assertIs(accepted["meta"]["durable"], False)
                    mutate("workspace.close", "close-buffered")
                    mutate("workspace.open", "reopen-buffered")
                    receipt = buffered_append("close-barrier", "buffer-one", "second")
                    self.assertIs(receipt["meta"]["durable"], True)
                    self.assertEqual(receipt["data"]["through"], "2")

                    accepted = buffered_append("unregister-barrier", "buffer-one", "third")
                    self.assertIs(accepted["meta"]["durable"], False)
                    mutate("workspace.unregister", "unregister-buffered")
                    rejected("session.get", "Workspace_closed", session_id="buffer-one")
                    registered = call("workspace.register", actor_id="agent",
                                      mutation_id="register-buffered", root=str(directory / "restored"))
                    self.assertIs(registered["meta"]["durable"], True)
                    receipt = buffered_append("unregister-barrier", "buffer-one", "third")
                    self.assertIs(receipt["meta"]["durable"], True)
                    self.assertEqual(receipt["data"]["through"], "3")

                    accepted = buffered_append("shutdown-barrier", "buffer-two", "second")
                    self.assertIs(accepted["meta"]["durable"], False)
                    call("daemon.shutdown")
                    self.assertEqual(daemon.wait(timeout=10), 0)
                    daemon = start()
                    preserved = buffered_append("shutdown-barrier", "buffer-two", "second")
                    self.assertIs(preserved["meta"]["durable"], True)
                    self.assertEqual(preserved["data"]["through"], "2")
                    self.assertEqual(durable, buffered_append("append-buffer-two", "buffer-two", "buffered-event"))
                    accepted = buffered_append("sigterm-barrier", "buffer-two", "third")
                    self.assertIs(accepted["meta"]["durable"], False)
                    daemon.terminate()
                    self.assertEqual(daemon.wait(timeout=10), 0)
                    daemon = start()
                    receipt = buffered_append("sigterm-barrier", "buffer-two", "third")
                    self.assertIs(receipt["meta"]["durable"], True)
                    self.assertEqual(receipt["data"]["through"], "3")

                    call("daemon.shutdown")
                    self.assertEqual(daemon.wait(timeout=10), 0)
                    daemon = start("--history-durability", "durable")

                    # Restore materialized the old logical journal as a loose
                    # prefix. Append fresh bytes that only exist in the native
                    # segment and pin the capture before its next publication.
                    restored_root = directory / "restored"
                    boundary = 256 * 1024 - 7
                    native_text = b"x" * boundary + b"native boundary needle\n"
                    native_payload = b"\xfe\x00native\x01" * 300
                    shared_text = b"one native blob shared by planning and history\n"
                    planning_text = [b"planning-only first resource bytes\n".ljust(64 * 1024, b"x"),
                                     b"planning-only second resource bytes\n"]
                    text_digest = hashlib.sha256(native_text).hexdigest()
                    payload_digest = hashlib.sha256(native_payload).hexdigest()
                    shared_digest = hashlib.sha256(shared_text).hexdigest()
                    planning_digests = [hashlib.sha256(bytes_).hexdigest() for bytes_ in planning_text]

                    def inline(bytes_):
                        return {"kind": "inline", "bytes_base64": base64.b64encode(bytes_).decode()}

                    native = dict(event, client_id="native", payload=inline(native_payload),
                                  searchable_text=inline(native_text))
                    native_receipt = mutate("session.append", "native-extent", session_id="buffer-two",
                                            events=[native])
                    native_ref, = native_receipt["data"]["events"]
                    mixed = read("session.get", session_id="buffer-two")
                    mixed_capture = mixed["meta"]["history_capture"]
                    mixed_head = mixed_capture["head"]
                    self.assertEqual(mixed["data"]["through"], "4")
                    self.assertTrue((restored_root / "history/journal.v1.wgs").is_file())
                    self.assertEqual((restored_root / "blobs" / hashlib.sha256(payload).hexdigest()).read_bytes(), payload)
                    for digest in (text_digest, payload_digest):
                        self.assertFalse((restored_root / "blobs" / digest).exists())

                    mutate("session.append", "after-mixed-pin", session_id="buffer-two",
                           events=[dict(event, client_id="after-mixed", payload=inline(shared_text))])
                    self.assertEqual(read("session.get", session_id="buffer-two")["data"]["through"], "5")
                    self.assertEqual(read("session.get", session_id="buffer-two", head=mixed_head), mixed)
                    mixed_page = read("history.read", session_id="buffer-two", direction="after", head=mixed_head)
                    self.assertEqual(mixed_page["data"]["through"], "4")
                    self.assertEqual(mixed_page["data"]["items"][-1]["event_ref"], native_ref)
                    mixed_payloads = read("history.payloads", event_refs=[native_ref, event_ref, native_ref],
                                          length="262144", head=mixed_head)
                    self.assertEqual(mixed_payloads["meta"]["history_capture"], mixed_capture)
                    self.assertEqual([item["event_ref"] for item in mixed_payloads["data"]["items"]],
                                     [native_ref, event_ref, native_ref])
                    self.assertEqual([base64.b64decode(item["payload"]["bytes_base64"])
                                      for item in mixed_payloads["data"]["items"]],
                                     [native_payload, payload, native_payload])
                    tail = read("history.payload", event_ref=native_ref, head=mixed_head,
                                part={"kind": "searchable_text"}, offset=str(boundary - 3))
                    self.assertEqual(base64.b64decode(tail["data"]["bytes_base64"]),
                                     native_text[boundary - 3:])
                    native_search = read("history.search", text="NATIVE BOUNDARY", head=mixed_head)
                    self.assertTrue(native_search["data"]["index_complete"])
                    hit, = native_search["data"]["items"]
                    self.assertEqual((hit["event_ref"], int(hit["byte_offset"])), (native_ref, boundary))
                    self.assertEqual(read("history.search", text="NATIVE BOUNDARY", head=head)["data"]["items"], [])

                    # Publish one history-first digest and two planning-first
                    # revisions. None should create a loose content file.
                    resource = call("resource.put_text", workspace_id="history", actor_id="agent",
                                    mutation_id="reuse-native-text", resource_id="shared-native",
                                    expected_revision="0", title="Shared", text=shared_text.decode())
                    self.assertIs(resource["meta"]["durable"], True)
                    for expected, bytes_ in enumerate(planning_text):
                        planned = call("resource.put_text", workspace_id="history", actor_id="agent",
                                       mutation_id=f"planning-first-{expected}", resource_id="planning-first",
                                       expected_revision=str(expected), title="Planning first", text=bytes_.decode())
                        self.assertIs(planned["meta"]["durable"], True)
                    self.assertTrue((restored_root / "planning.journal.v1.wgs").is_file())
                    for digest in [text_digest, payload_digest, shared_digest, *planning_digests]:
                        self.assertFalse((restored_root / "blobs" / digest).exists())

                    # Recover the planning extent map before History first
                    # references those digests. Exercise both append modes.
                    call("daemon.shutdown")
                    self.assertEqual(daemon.wait(timeout=10), 0)
                    daemon = start("--history-durability", "durable")
                    planning_reads = []
                    adopted = []
                    for index, (digest, bytes_) in enumerate(zip(planning_digests, planning_text)):
                        if index == 1:
                            call("daemon.shutdown")
                            self.assertEqual(daemon.wait(timeout=10), 0)
                            daemon = start()
                        version = str(index + 1)
                        body = call("resource.read", workspace_id="history",
                                    resource_id="planning-first", version=version)
                        self.assertEqual(body["data"]["text"].encode(), bytes_)
                        chunk = call("resource.read_chunk", workspace_id="history",
                                     resource_id="planning-first", version=version, offset="3", length="12")
                        self.assertEqual(base64.b64decode(chunk["data"]["data_base64"]), bytes_[3:15])
                        planning_reads.append(body)
                        blob = {"digest": digest, "size_bytes": str(len(bytes_))}
                        content = {"kind": "blob", "blob": blob}
                        params = dict(workspace_id="history", actor_id="agent", mutation_id=f"adopt-{index}",
                                      session_id="buffer-two",
                                      events=[dict(event, client_id=f"adopt-{index}", payload=content,
                                                   searchable_text=content, attachments=[blob])])
                        receipt = call("session.append", **params)
                        self.assertIs(receipt["meta"]["durable"], index == 0)
                        deadline = time.monotonic() + 10
                        while not receipt["meta"]["durable"]:
                            self.assertLess(time.monotonic(), deadline)
                            time.sleep(.01)
                            receipt = call("session.append", **params)
                        ref_, = receipt["data"]["events"]
                        attachment = read("history.payload", event_ref=ref_,
                                          part={"kind": "attachment", "index": "0"},
                                          length="262144", max_bytes="131072")
                        self.assertEqual(base64.b64decode(attachment["data"]["bytes_base64"]), bytes_)
                        adopted.append((ref_, attachment))
                        self.assertFalse((restored_root / "blobs" / digest).exists())
                    query = call("search.query", workspace_id="history", text="second resource bytes", freshness="published")
                    self.assertIn("planning-first", [hit["source"].get("resource_id")
                                                       for hit in query["data"]["items"]])
                    mixed_export = directory / "mixed-export"
                    mixed_manifest = export_workspace("export-mixed", mixed_export)
                    expected_blobs = [(text_digest, native_text), (payload_digest, native_payload),
                                      (shared_digest, shared_text), *zip(planning_digests, planning_text)]
                    for digest, bytes_ in expected_blobs:
                        relative = "portable/blobs/" + digest
                        self.assertEqual(mixed_manifest["files"][relative], digest)
                        self.assertEqual((mixed_export / relative).read_bytes(), bytes_)
                    self.assertEqual((mixed_export / "resources" / (planning_digests[0] + ".bin")).read_bytes(),
                                     planning_text[0])
                    self.assertNotIn("portable/history/journal.v1.wgs", mixed_manifest["files"])
                    self.assertNotIn("portable/planning.journal.v1.wgs", mixed_manifest["files"])
                    mutate("workspace.unregister", "unregister-mixed")
                    call("workspace.restore", actor_id="agent", mutation_id="restore-mixed",
                         directory=str(mixed_export), root=str(directory / "restored-mixed"))
                    mutate("workspace.open", "open-mixed")
                    self.assertEqual(read("history.read", session_id="buffer-two", direction="after", head=mixed_head), mixed_page)
                    self.assertEqual(read("history.search", text="NATIVE BOUNDARY", head=mixed_head), native_search)
                    self.assertEqual(read("history.payloads", event_refs=[native_ref, event_ref, native_ref],
                                          length="262144", head=mixed_head), mixed_payloads)
                    for index, before in enumerate(planning_reads):
                        if index == 1:
                            call("daemon.shutdown")
                            self.assertEqual(daemon.wait(timeout=10), 0)
                            daemon = start()
                        version = str(index + 1)
                        after = call("resource.read", workspace_id="history", resource_id="planning-first",
                                     version=version)
                        self.assertEqual(after, before)
                        ref_, attachment = adopted[index]
                        self.assertEqual(
                            read("history.payload", event_ref=ref_,
                                 head=attachment["meta"]["history_capture"]["head"],
                                 part={"kind": "attachment", "index": "0"},
                                 length="262144", max_bytes="131072"),
                            attachment)
                    call("daemon.shutdown")
                    self.assertEqual(daemon.wait(timeout=10), 0)
                finally:
                    if daemon is not None and daemon.poll() is None:
                        daemon.terminate()
                        try:
                            daemon.wait(timeout=5)
                        except subprocess.TimeoutExpired:
                            daemon.kill()
                            daemon.wait()


if __name__ == "__main__":
    unittest.main()
