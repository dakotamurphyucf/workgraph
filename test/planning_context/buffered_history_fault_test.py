"""Check buffered history admission, publication and recovery at fault boundaries."""

from contextlib import ExitStack
import hashlib
import json
import select
import socket
import struct
import time

from concurrent_commit_test import (
    FaultBoundary,
    journal_frames,
    IDENTITY,
    PlanningDaemonTestCase,
    TARGET,
    response,
    run_daemon_tests,
)


def batches(segment):
    return [(digest, json.loads(record)) for frame in journal_frames(segment)
            for kind, digest, record in frame if kind == 1]


class BufferedHistoryFaultTest(PlanningDaemonTestCase):
    def segment(self):
        return self.workspace / "history/journal.v1.wgs"

    def create_parameters(self, session):
        return {**IDENTITY, "mutation_id": f"create-{session}", "session_id": session,
                "title": session}

    def append_parameters(self, mutation, *, session="trace", payload=None):
        if payload is None:
            payload = {"kind": "inline", "bytes_base64": "aGk="}
        return {
            **IDENTITY, "mutation_id": mutation, "session_id": session,
            "events": [{"client_id": mutation, "role": "assistant", "kind": "message",
                        "phase": "completed", "payload": payload}],
        }

    def assert_buffered(self, accepted, session):
        self.assertIs(accepted["meta"]["durable"], False)
        self.assertEqual(accepted["data"], {"session_id": session})

    def send_planning_gate(self):
        return self.send("comment.add", {
            **IDENTITY, "mutation_id": "gate", "comment_id": "gate",
            "target": TARGET, "body": "Admission gate",
        }, timeout=30)

    def wait_for_durable_append(self, request):
        deadline = time.monotonic() + 10
        while True:
            receipt = self.ok("session.append", request)
            if receipt["meta"]["durable"]:
                return receipt
            self.assertLess(time.monotonic(), deadline, self.log.read_text())
            time.sleep(.01)

    def check_group(self, *, kill, phase, when="before", tear=False):
        segment = self.segment()
        fault = FaultBoundary(phase, segment, when=when)
        complete = phase == "file_sync" and not tear
        self.seed("pause-twice" if kill else "pause-then-error", second_fault=fault)
        creates, requests = [], []
        for index in range(2):
            session = f"session-{index}"
            create = self.create_parameters(session)
            creates.append((create, self.ok("session.create", create)))
            requests.append(self.append_parameters(f"buffer-{index}", session=session))
        original = segment.read_bytes()
        previous, _ = batches(original)[-1]
        self.arm.touch()
        with ExitStack() as sockets:
            gate = sockets.enter_context(self.send_planning_gate())
            try:
                self.wait_for_publish_boundary()
                # Queue both appends before the flush timer can dispatch. The
                # create retry bars admission without changing the history head.
                create, created = creates[0]
                barrier = sockets.enter_context(self.send("session.create", create, timeout=30))
                self.wait_for_queue_depth(1)
                clients = []
                for depth, request in enumerate(requests, start=2):
                    clients.append(sockets.enter_context(
                        self.send("session.append", request, timeout=30)))
                    self.wait_for_queue_depth(depth)
                self.release.touch()
                self.result(response(gate))
                self.assertEqual(self.result(response(barrier)), created)
                for request, client in zip(requests, clients, strict=True):
                    self.assert_buffered(self.result(response(client)), request["session_id"])
                self.wait_for_publish_boundary(second=True)

                observed = segment.read_bytes()
                if phase == "write":
                    self.assertEqual(observed, original)
                else:
                    self.assertTrue(observed.startswith(original))
                    group = batches(observed[len(original):])
                    self.assertEqual(len(group), 2)
                    for index, (digest, member) in enumerate(group):
                        self.assertEqual(member["key"], f"owner:buffer-{index}")
                        self.assertEqual(member["sequence"], str(index + 3))
                        self.assertEqual(member["previous"], previous)
                        previous = digest
                    if tear:
                        # The writer is parked before fsync. Model a persisted
                        # strict prefix of the new group, including its header.
                        with segment.open("r+b") as file:
                            file.truncate(len(original) + 60)
                if kill:
                    self.stop()
                    self.start()
                else:
                    self.second_release.touch()
                    deadline = time.monotonic() + 10
                    while True:
                        retry = self.call("session.append", requests[0])
                        if "error" in retry:
                            self.kind(retry, "Outcome_unknown")
                            break
                        self.assertFalse(self.result(retry)["meta"]["durable"])
                        self.assertLess(time.monotonic(), deadline, self.log.read_text())
                        time.sleep(.01)
                    self.ok("workspace.close", {**IDENTITY, "mutation_id": "close-fenced"})
                    self.ok("workspace.open", {**IDENTITY, "mutation_id": "reopen-fenced"})
            finally:
                self.release.touch()
                self.second_release.touch()

        for request in requests:
            session = request["session_id"]
            view = self.workspace_read("session.get", session_id=session)
            self.assertEqual(view["data"]["through"], "1" if complete else "0")
        for request in requests:
            deadline = time.monotonic() + 10
            while True:
                receipt = self.ok("session.append", request)
                if receipt["meta"]["durable"]:
                    break
                self.assertFalse(complete, "a recovered exact receipt cannot return pending")
                self.assertLess(time.monotonic(), deadline, self.log.read_text())
                time.sleep(.01)
            self.assertEqual(receipt["data"], {
                "session_id": request["session_id"], "through": "1",
                "events": [{"session_id": request["session_id"], "sequence": "1"}],
            })
            self.assertEqual(self.ok("session.append", request), receipt)

    def test_kill_before_segment_write_recovers_only_prior_history(self):
        self.check_group(kill=True, phase="write")

    def test_kill_with_torn_final_frame_recovers_only_prior_history(self):
        self.check_group(kill=True, phase="file_sync", tear=True)

    def test_kill_after_segment_sync_recovers_both_exact_receipts(self):
        self.check_group(kill=True, phase="file_sync", when="after")

    def test_write_failure_fences_before_recovery(self):
        self.check_group(kill=False, phase="write")

    def test_sync_failure_fences_before_recovering_complete_frame(self):
        self.check_group(kill=False, phase="file_sync")

    def test_inline_admission_during_planning_sync_preserves_deferred_append_order(self):
        self.seed("pause")
        self.ok("session.create", self.create_parameters("trace"))
        original = self.append_parameters("original")
        self.wait_for_durable_append(original)
        first, second = (self.append_parameters(name) for name in ("first", "second"))
        text = "A blob introduced by the parked planning mutation"
        content = text.encode()
        referenced = self.append_parameters("referenced", payload={
            "kind": "blob", "blob": {
                "digest": hashlib.sha256(content).hexdigest(), "size_bytes": str(len(content)),
            },
        })
        deferred = self.append_parameters("deferred")

        self.arm.touch()
        with ExitStack() as sockets:
            writer = sockets.enter_context(self.send("resource.put_text", {
                **IDENTITY, "mutation_id": "resource", "resource_id": "resource",
                "expected_revision": "0", "title": "New resource", "text": text,
            }, timeout=30))
            try:
                self.wait_for_publish_boundary()
                accepted = self.ok("session.append", first)
                self.assert_buffered(accepted, "trace")
                self.assertEqual(self.ok("session.append", first), accepted)
                self.assert_buffered(self.ok("session.append", second), "trace")
                pending_clients = []
                for depth, request in enumerate((referenced, deferred), start=1):
                    pending_clients.append(sockets.enter_context(
                        self.send("session.append", request, timeout=30)))
                    self.wait_for_queue_depth(depth)
                self.assertEqual(select.select([writer, *pending_clients], [], [], 0)[0], [])
            finally:
                self.release.touch()

            self.assertIs(self.result(response(writer))["meta"]["durable"], True)
            ref_append, later_append = pending_clients
            self.assert_buffered(self.result(response(ref_append)), "trace")
            self.assert_buffered(self.result(response(later_append)), "trace")

        requests = (original, first, second, referenced, deferred)
        receipts = [self.wait_for_durable_append(request) for request in requests]
        self.assertEqual([receipt["data"]["events"] for receipt in receipts], [
            [{"session_id": "trace", "sequence": str(sequence)}]
            for sequence in range(1, len(requests) + 1)
        ])
        self.stop()
        self.start()
        for request, receipt in zip(requests, receipts, strict=True):
            self.assertEqual(self.ok("session.append", request), receipt)

    def test_queued_inline_append_is_served_during_grouped_planning_sync(self):
        self.group = True
        self.seed("pause-twice")
        create = self.create_parameters("trace")
        created = self.ok("session.create", create)
        early = self.append_parameters("early")
        linked = self.append_parameters("linked")
        linked["events"][0]["resource_versions"] = [{"resource_id": "resource", "revision": "1"}]

        self.arm.touch()
        with ExitStack() as sockets:
            writer = sockets.enter_context(self.send_planning_gate())
            try:
                self.wait_for_publish_boundary()
                # Keep the append queued through the first window. The next two
                # writes then share a sync, with no new append to wake the queue.
                commands = [
                    ("session.create", create),
                    ("comment.add", {**IDENTITY, "mutation_id": "group-comment",
                                     "target": TARGET, "body": "Grouped planning write"}),
                    ("resource.put_text", {**IDENTITY, "mutation_id": "group-resource",
                                           "resource_id": "resource", "expected_revision": "0",
                                           "title": "Resource", "text": "New version"}),
                    ("session.append", early),
                    ("session.append", linked),
                ]
                clients = []
                for depth, (method, params) in enumerate(commands, start=1):
                    clients.append(sockets.enter_context(self.send(method, params, timeout=30)))
                    self.wait_for_queue_depth(depth)
                self.release.touch()
                self.wait_for_publish_boundary(second=True, sequence="4")
                barrier, comment, resource, inline, version_ref = clients
                self.result(response(writer))
                self.assertEqual(self.result(response(barrier)), created)
                self.assert_buffered(self.result(response(inline)), "trace")
                self.assertEqual(select.select([comment, resource, version_ref], [], [], 0)[0], [])
            finally:
                self.release.touch()
                self.second_release.touch()
            self.result(response(comment))
            self.result(response(resource))
            self.assert_buffered(self.result(response(version_ref)), "trace")

        self.assertEqual(self.wait_for_durable_append(early)["data"]["through"], "1")
        self.assertEqual(self.wait_for_durable_append(linked)["data"]["through"], "2")

    def test_durable_append_retry_waits_for_planning_sync(self):
        self.seed("pause")
        self.ok("session.create", self.create_parameters("trace"))
        request = self.append_parameters("original")
        receipt = self.wait_for_durable_append(request)
        self.arm.touch()
        with ExitStack() as sockets:
            writer = sockets.enter_context(self.send_planning_gate())
            try:
                self.wait_for_publish_boundary()
                retry = sockets.enter_context(self.send("session.append", request, timeout=30))
                self.wait_for_queue_depth(1)
                self.assertEqual(select.select([writer, retry], [], [], 0)[0], [])
            finally:
                self.release.touch()
            self.result(response(writer))
            self.assertEqual(self.result(response(retry)), receipt)

    def test_failed_planning_sync_fences_early_appends_until_reopen(self):
        self.seed("pause-error")
        self.ok("session.create", self.create_parameters("trace"))
        original, early = (self.append_parameters(name) for name in ("original", "early"))
        durable = self.wait_for_durable_append(original)
        committed_segment = self.segment().read_bytes()
        self.arm.touch()
        with self.send_planning_gate() as writer:
            try:
                self.wait_for_publish_boundary()
                accepted = self.ok("session.append", early)
                self.assert_buffered(accepted, "trace")
                self.assertEqual(self.ok("session.append", early), accepted)
            finally:
                self.release.touch()
            self.kind(response(writer), "Outcome_unknown")

        self.kind(self.call("session.append", original), "Outcome_unknown")
        self.kind(self.call("session.append", early), "Outcome_unknown")
        self.kind(self.call("session.append", self.append_parameters("while-fenced")),
                  "Outcome_unknown")
        self.assertEqual(self.segment().read_bytes(), committed_segment)

        close = {**IDENTITY, "mutation_id": "close-fenced"}
        closed = self.call("workspace.close", close)
        if "error" in closed:
            # Close can discover the fenced tail before background flush does.
            self.kind(closed, "Outcome_unknown")
            closed = self.call("workspace.close", close)
        self.result(closed)
        self.ok("workspace.open", {**IDENTITY, "mutation_id": "reopen-fenced"})

        planning = self.ok("workspace.receipt", {**IDENTITY, "mutation_id": "gate"})["data"]
        self.assertEqual(planning["status"], "committed")
        self.assertEqual(self.segment().read_bytes(), committed_segment)
        self.assertEqual(self.workspace_read("session.get", session_id="trace")["data"]["through"], "1")
        self.assertEqual(self.ok("session.append", original), durable)
        self.assert_buffered(self.ok("session.append", early), "trace")
        receipt = self.wait_for_durable_append(early)
        self.assertEqual(receipt["data"]["events"], [{"session_id": "trace", "sequence": "2"}])
        self.assertEqual(self.ok("session.append", early), receipt)

    def check_lifecycle_barrier(self, method, params, *, rejected):
        self.seed("pause")
        self.ok("session.create", self.create_parameters("trace"))
        before, after = (self.append_parameters(name) for name in ("before", "after"))
        self.arm.touch()
        with ExitStack() as sockets:
            writer = sockets.enter_context(self.send_planning_gate())
            try:
                self.wait_for_publish_boundary()
                self.assert_buffered(self.ok("session.append", before), "trace")
                barrier = sockets.enter_context(self.send(method, {
                    **IDENTITY, "mutation_id": "barrier", **params,
                }, timeout=30))
                self.wait_for_queue_depth(1)
                later = sockets.enter_context(self.send("session.append", after, timeout=30))
                self.wait_for_queue_depth(2)
                retry = sockets.enter_context(self.send("session.append", before, timeout=30))
                self.wait_for_queue_depth(3)
                self.assertEqual(select.select([writer, barrier, retry, later], [], [], 0)[0], [])
            finally:
                self.release.touch()

            self.result(response(writer))
            self.result(response(barrier))
            retry_answer = response(retry)
            self.kind(response(later), rejected)

        if method == "workspace.close":
            self.kind(retry_answer, "Workspace_closed")
            self.ok("workspace.open", {**IDENTITY, "mutation_id": "reopen"})
        receipt = self.ok("session.append", before)
        if method == "session.archive":
            self.assertEqual(self.result(retry_answer), receipt)
        self.assertIs(receipt["meta"]["durable"], True)
        self.assertEqual(receipt["data"]["events"], [{"session_id": "trace", "sequence": "1"}])
        view = self.workspace_read("session.get", session_id="trace")["data"]
        self.assertEqual(view["through"], "1")
        self.assertIs(view["session"]["archived"], method == "session.archive")

    def test_queued_session_archive_precedes_later_inline_append_and_pending_retry(self):
        self.check_lifecycle_barrier("session.archive", {"session_id": "trace"}, rejected="Conflict")

    def test_queued_workspace_close_precedes_later_inline_append_and_pending_retry(self):
        self.check_lifecycle_barrier("workspace.close", {}, rejected="Workspace_closed")

    def test_lifecycle_requests_without_params_receive_application_errors(self):
        self.seed(None)
        for method in ("session.create", "session.archive", "workspace.open", "workspace.close",
                       "workspace.unregister", "workspace.retention_run", "workspace.ticket_archive"):
            with self.subTest(method=method):
                message = json.dumps({
                    "jsonrpc": "2.0", "workgraph_api": "0.7", "id": method, "method": method,
                }).encode()
                with socket.socket(socket.AF_UNIX) as client:
                    client.settimeout(10)
                    client.connect(str(self.address))
                    client.sendall(struct.pack(">I", len(message)) + message)
                    answer = response(client)
                self.kind(answer, "Invalid_argument")
                self.assertEqual(answer["id"], method)
                self.assertEqual(answer["error"]["code"], -32000)

    def test_published_search_replies_before_buffered_head_is_durable(self):
        self.seed("pause", history_publication=True)
        self.ok("session.create", {
            **IDENTITY, "mutation_id": "create-search", "session_id": "search",
            "title": "Search publication",
        })

        def append_parameters(index):
            text = {"kind": "inline", "bytes_base64": "bmVlZGxl"}
            return {
                **IDENTITY, "mutation_id": f"search-event-{index}", "session_id": "search",
                "events": [{"client_id": f"event-{index}", "role": "assistant",
                            "kind": "message", "phase": "completed", "payload": text,
                            "searchable_text": text}],
            }

        deadline = time.monotonic() + 10
        while not self.ok("session.append", append_parameters(1))["meta"]["durable"]:
            self.assertLess(time.monotonic(), deadline)
            time.sleep(.01)
        before = self.workspace_read("session.get", session_id="search")["meta"]["history_capture"]
        self.arm.touch()
        try:
            accepted = self.ok("session.append", append_parameters(2))
            self.assertIs(accepted["meta"]["durable"], False)
            self.wait_for_publish_boundary(sequence="1")
            visible_head, _ = batches(self.segment().read_bytes())[-1]
            self.assertNotEqual(visible_head, before["head"])

            prior = self.workspace_read("history.search", text="needle", freshness="published")
            self.assertFalse(self.release.exists())
            self.assertEqual(prior["meta"]["history_capture"], before)
            self.assertIs(prior["data"]["index_complete"], True)
            self.assertEqual([hit["event_ref"]["sequence"] for hit in prior["data"]["items"]], ["1"])
        finally:
            self.release.touch()

        deadline = time.monotonic() + 10
        while not self.ok("session.append", append_parameters(2))["meta"]["durable"]:
            self.assertLess(time.monotonic(), deadline, self.log.read_text())
            time.sleep(.01)
        current = self.workspace_read("history.search", text="needle")
        self.assertEqual(current["meta"]["history_capture"]["head"], visible_head)
        self.assertEqual([hit["event_ref"]["sequence"] for hit in current["data"]["items"]], ["1", "2"])

    def test_durable_planning_continues_during_buffered_head_publication(self):
        self.seed("pause", history_publication=True)
        self.ok("session.create", {
            **IDENTITY, "mutation_id": "create-trace", "session_id": "trace",
            "title": "Planning alongside buffered history",
        })

        def append_parameters(index):
            return {
                **IDENTITY, "mutation_id": f"event-{index}", "session_id": "trace",
                "events": [{"client_id": f"event-{index}", "role": "assistant",
                            "kind": "message", "phase": "completed",
                            "payload": {"kind": "inline", "bytes_base64": "aGk="}}],
            }

        first, second = append_parameters(1), append_parameters(2)
        self.arm.touch()
        try:
            self.assertFalse(self.ok("session.append", first)["meta"]["durable"])
            self.wait_for_publish_boundary(sequence="1")
            # The complete frame is visible on disk. Until sync completes,
            # views and receipts use the prior committed capture.
            _, latest = batches(self.segment().read_bytes())[-1]
            self.assertEqual(latest["sequence"], "2")
            self.assertEqual(self.workspace_read("session.get", session_id="trace")["data"]["through"], "0")
            self.assertFalse(self.ok("session.append", first)["meta"]["durable"])
            self.assertFalse(self.ok("session.append", second)["meta"]["durable"])
            planning = self.ok("comment.add", {
                **IDENTITY, "mutation_id": "during-history", "comment_id": "during-history",
                "target": TARGET, "body": "A durable planning write during history sync",
            })
            self.assertEqual(planning["meta"], {"workspace_revision": "2", "durable": True})
            ticket = self.workspace_read("ticket.context", ticket_id="task")
            self.assertEqual(ticket["meta"]["workspace_revision"], "2")
            self.assertFalse(self.release.exists())
        finally:
            self.release.touch()

        receipts = []
        for expected, request in enumerate((first, second), start=1):
            deadline = time.monotonic() + 10
            while True:
                receipt = self.ok("session.append", request)
                if receipt["meta"]["durable"]:
                    break
                self.assertLess(time.monotonic(), deadline, self.log.read_text())
                time.sleep(.01)
            self.assertEqual(receipt["data"]["through"], str(expected))
            receipts.append(receipt)
        self.stop()
        self.start()
        self.assertEqual(self.workspace_read("ticket.context", ticket_id="task"), ticket)
        for request, receipt in zip((first, second), receipts, strict=True):
            self.assertEqual(self.ok("session.append", request), receipt)


if __name__ == "__main__":
    run_daemon_tests()
