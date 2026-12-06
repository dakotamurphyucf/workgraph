"""Check planning publication and recovery at controlled filesystem boundaries."""

from contextlib import contextmanager, ExitStack
from dataclasses import dataclass
import errno
import hashlib
import json
import os
from pathlib import Path
import select
import socket
import struct
import subprocess
import sys
import tempfile
import time
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from daemon_ready import is_current_daemon_ready

IDENTITY = {"workspace_id": "demo", "actor_id": "owner", "mutation_id": "change"}
TARGET = {"kind": "ticket", "id": "task"}
READS = (
    ("ticket.context", {"ticket_id": "task"}),
    ("ticket.list", {}),
    ("comment.list", {"target": TARGET}),
)
OPERATIONS = [
    {
        "method": "ticket.update",
        "params": {"ticket_id": "task", "expected_revision": "1", "title": "Updated"},
    },
    {
        "method": "ticket.create",
        "params": {"ticket_id": "blocker", "title": "Prerequisite"},
    },
    {
        "method": "dependency.add",
        "params": {"ticket_id": "task", "prerequisite_id": "blocker"},
    },
    {
        "method": "comment.add",
        "params": {"comment_id": "note", "target": TARGET, "body": "Updated instructions"},
    },
]


def response(client):
    def exact(length):
        data = bytearray()
        while len(data) < length:
            chunk = client.recv(length - len(data))
            if not chunk:
                raise EOFError("daemon disconnected before responding")
            data.extend(chunk)
        return data

    return json.loads(exact(struct.unpack(">I", exact(4))[0]))


def journal_frames(segment):
    """Decode and verify the physical framing before making test assertions."""
    offset = 0
    while offset < len(segment):
        magic, length, complemented, expected = struct.unpack_from(">8sII32s", segment, offset)
        assert magic == b"WGSEG001" and complemented == (length ^ 0xffffffff)
        offset += 48
        body = segment[offset:offset + length]
        assert len(body) == length and hashlib.sha256(body).digest() == expected
        offset += length
        assert segment[offset:offset + 8] == b"WGEND001"
        offset += 8
        count, = struct.unpack_from(">I", body)
        cursor = 4
        entries = []
        for _ in range(count):
            kind, digest, size = struct.unpack_from(">B32sI", body, cursor)
            cursor += 37
            record = body[cursor:cursor + size]
            assert len(record) == size and hashlib.sha256(record).digest() == digest
            assert kind == 1 or kind == 2
            cursor += size
            entries.append((kind, digest.hex(), record))
        assert cursor == len(body)
        yield entries


@dataclass(frozen=True)
class FaultBoundary:
    phase: str
    path: Path
    when: str = "before"
    occurrence: int = 1
    exact: bool = True


class PlanningDaemonTestCase(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="wg-read-", dir="/tmp")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name).resolve()
        self.address = self.root / "s"
        self.workspace = self.root / "workspace"
        self.arm = self.root / "arm"
        self.fired = self.root / "arm.fired"
        self.release = self.root / "arm.release"
        self.second_fired = self.root / "arm.second.fired"
        self.second_release = self.root / "arm.second.release"
        self.log = self.root / "daemon.log"
        self.sync_trace = self.root / "sync.trace"
        self.trace_syncs = False
        self.daemon = None
        self.promote = False
        self.group = False
        self.group_flags = []
        self.addCleanup(self.stop)

    def start(self, action=None, *, second_fault=None, history_publication=False):
        env = {**os.environ, "EIO_BACKEND": "posix"}
        if action:
            env.update(
                LD_PRELOAD=str(SHIM),
                WG_FAULT_ARM=str(self.arm),
                WG_FAULT_ACTION=action,
                WG_FAULT_MATCH=str(self.workspace / ("history/journal.v1.wgs" if history_publication
                                                    else "planning.journal.v1.wgs")),
                WG_FAULT_EXACT="1",
                WG_FAULT_ERRNO=str(errno.EIO),
                WG_FAULT_PHASE="file_sync",
                WG_FAULT_WHEN="before",
                WG_FAULT_N="1",
            )
            if self.trace_syncs:
                env.update(WG_FAULT_SYNC_TRACE=str(self.sync_trace),
                           WG_FAULT_SYNC_TRACE_ROOT=str(self.workspace))
            if second_fault is not None:
                env.update(
                    WG_FAULT_SECOND_PHASE=second_fault.phase,
                    WG_FAULT_SECOND_MATCH=str(second_fault.path),
                    WG_FAULT_SECOND_WHEN=second_fault.when,
                    WG_FAULT_SECOND_N=str(second_fault.occurrence),
                )
                if second_fault.exact:
                    env["WG_FAULT_SECOND_EXACT"] = "1"
        with self.log.open("ab") as log:
            log_offset = log.tell()
            self.daemon = subprocess.Popen(
                [str(EXE), "serve", str(self.root / "registry"), str(self.address),
                 *(["--promote-waiting-reads"] if self.promote else []),
                 *([] if self.group else ["--individual-planning-writes"]), *self.group_flags],
                env=env, stdout=log, stderr=log,
            )
        deadline = time.monotonic() + 10
        while not is_current_daemon_ready(self.address, self.log, log_offset):
            self.assertIsNone(self.daemon.poll(), self.log.read_text())
            self.assertLess(time.monotonic(), deadline, self.log.read_text())
            time.sleep(.01)

    def stop(self):
        if self.daemon is not None:
            if self.daemon.poll() is None:
                self.daemon.kill()
                self.daemon.wait(timeout=10)
            self.daemon = None

    @contextmanager
    def send(self, method, params, *, timeout=10):
        message = json.dumps({
            "jsonrpc": "2.0", "workgraph_api": "0.7", "id": "read-regression",
            "method": method, "params": params,
        }).encode()
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(timeout)
            client.connect(str(self.address))
            client.sendall(struct.pack(">I", len(message)) + message)
            yield client

    def call(self, method, params):
        with self.send(method, params) as client:
            try:
                return response(client)
            except TimeoutError as error:
                raise AssertionError(f"{method} timed out waiting for its response") from error

    def ok(self, method, params):
        return self.result(self.call(method, params))

    def result(self, answer):
        self.assertIn("result", answer, answer)
        return answer["result"]

    def kind(self, answer, expected):
        self.assertIn("error", answer, answer)
        self.assertEqual(answer["error"]["data"]["kind"], expected, answer)

    def workspace_read(self, method, **params):
        return self.ok(method, {"workspace_id": "demo", **params})

    def seed(self, action, **fault):
        self.start(action, **fault)
        self.ok("workspace.create", {
            **IDENTITY, "mutation_id": "workspace", "name": "Read regression",
            "root": str(self.workspace),
        })
        seed = self.ok("transaction.apply", {
            **IDENTITY, "mutation_id": "seed",
            "operations": [
                {"method": "ticket.create", "params": {"ticket_id": "task", "title": "Original"}},
                {"method": "ticket.create", "params": {"ticket_id": "other", "title": "Other"}},
            ],
        })
        self.assertEqual(seed["meta"]["workspace_revision"], "1")

    def planning_segment(self):
        return self.workspace / "planning.journal.v1.wgs"

    def planning_frames(self):
        return list(journal_frames(self.planning_segment().read_bytes()))

    def head(self):
        for frame in reversed(self.planning_frames()):
            for kind, digest, record in reversed(frame):
                if kind == 1:
                    return {"digest": digest, "sequence": json.loads(record)["sequence"]}
        return json.loads((self.workspace / "HEAD.json").read_text())

    def wait_for_publish_boundary(self, *, second=False, sequence="2"):
        marker = self.second_fired if second else self.fired
        deadline = time.monotonic() + 10
        while not marker.is_file():
            self.assertIsNone(self.daemon.poll(), self.log.read_text())
            self.assertLess(time.monotonic(), deadline, f"publication barrier {marker.name} was not reached")
            time.sleep(.01)
        self.assertEqual(self.head()["sequence"], sequence)

    def wait_for_queue_depth(self, expected):
        deadline = time.monotonic() + 10
        while True:
            load = self.ok("daemon.load", {})["data"]
            if int(load["queued_operations"]) == expected:
                return
            self.assertLess(time.monotonic(), deadline, load)
            time.sleep(.01)


class ConcurrentCommitTest(PlanningDaemonTestCase):
    def snapshot(self):
        return [self.workspace_read(method, **params) for method, params in READS]

    def assert_ticket_get_alias(self, context):
        result = subprocess.run(
            [str(EXE), "call", str(self.address), "ticket.get",
             json.dumps({"workspace_id": "demo", "ticket_id": "task"})],
            capture_output=True, text=True, timeout=10,
        )
        self.assertEqual(result.returncode, 0, (result.stdout, result.stderr))
        self.assertEqual(json.loads(result.stdout)["result"], context)

    def assert_snapshot(self, snapshot, *, revision, title, blockers, ticket_ids, comment_bodies):
        context, listing, discussion = snapshot
        for view in snapshot:
            self.assertEqual(view["meta"]["workspace_revision"], revision)
        self.assertEqual(context["data"]["ticket"]["title"], title)
        self.assertEqual(context["data"]["blocker_ticket_ids"], blockers)
        tickets = {row["ticket_id"]: row["title"] for row in listing["data"]["items"]}
        self.assertEqual(len(listing["data"]["items"]), len(ticket_ids))
        self.assertEqual(set(tickets), set(ticket_ids))
        self.assertEqual(tickets["task"], title)
        self.assertEqual([item["body"] for item in discussion["data"]["items"]], comment_bodies)

    def assert_previous_revision_while_parked(self, committed, continuation, page):
        self.assertEqual(self.snapshot(), committed)
        self.assert_ticket_get_alias(committed[0])
        self.assertEqual(self.workspace_read("ticket.list", **continuation), page)
        self.kind(self.call("ticket.context", {"workspace_id": "demo", "ticket_id": "blocker"}),
                  "Not_found")

    def assert_committed_revision(self, receipt):
        self.assertIs(receipt["meta"]["durable"], True)
        self.assertEqual(receipt["meta"]["workspace_revision"], "2")
        self.assertEqual([item["method"] for item in receipt["data"]["results"]],
                         [item["method"] for item in OPERATIONS])
        current = self.snapshot()
        self.assert_snapshot(current, revision="2", title="Updated", blockers=["blocker"],
                             ticket_ids=["other", "task", "blocker"],
                             comment_bodies=["Updated instructions"])
        self.assert_ticket_get_alias(current[0])
        blocker = self.workspace_read("ticket.context", ticket_id="blocker")
        self.assertEqual(blocker["data"]["ticket"]["title"], "Prerequisite")

    def check_interleaving(self, *, action):
        self.seed(action)
        committed = self.snapshot()
        self.assert_snapshot(committed, revision="1", title="Original", blockers=[],
                             ticket_ids=["other", "task"], comment_bodies=[])
        first = self.workspace_read("ticket.list", limit="1")
        continuation = {
            "limit": "1", "offset": first["data"]["next_offset"],
            "at_revision": first["meta"]["workspace_revision"],
        }
        self.assertEqual(continuation["offset"], "1")
        page = self.workspace_read("ticket.list", **continuation)
        params = {**IDENTITY, "operations": OPERATIONS}
        self.arm.touch()
        with self.send("transaction.apply", params, timeout=50) as writer:
            self.wait_for_publish_boundary()
            with self.send("transaction.apply", params, timeout=50) as retry:
                try:
                    self.assert_previous_revision_while_parked(committed, continuation, page)
                    self.assertEqual(select.select([writer, retry], [], [], 0)[0], [],
                                     "a mutation replied before durable publication")
                finally:
                    self.release.touch()
                original_answer = response(writer)
                if action == "pause":
                    self.assertIn("result", original_answer, original_answer)
                    # Issue fresh reads as soon as the original writer has its
                    # acknowledgement, before awaiting the queued retry.
                    self.assert_committed_revision(original_answer["result"])
                retry_answer = response(retry)

        if action == "pause-error":
            self.kind(original_answer, "Outcome_unknown")
            self.kind(retry_answer, "Outcome_unknown")
            self.assertEqual(self.snapshot(), committed)
            feed = self.workspace_read("changes.read", after="1")["data"]
            self.assertEqual((feed["through"], feed["items"]), ("1", []))
            self.kind(self.call("workspace.receipt", IDENTITY), "Outcome_unknown")
            self.kind(self.call("ticket.create", {
                **IDENTITY, "mutation_id": "while-fenced",
                "ticket_id": "fenced", "title": "Fenced",
            }), "Outcome_unknown")
            self.stop()
            self.start()
        else:
            self.assertEqual(retry_answer, original_answer)

        stored = self.ok("workspace.receipt", IDENTITY)["data"]
        self.assertEqual(stored["status"], "committed")
        receipt = self.ok("transaction.apply", params)
        self.assertEqual(receipt, stored["response"])
        if action == "pause":
            self.assertEqual(receipt, original_answer["result"])
        else:
            self.assert_committed_revision(receipt)
        self.kind(self.call("ticket.list", {"workspace_id": "demo", **continuation}), "Conflict")

    def test_planning_read_finishes_during_history_publication(self):
        self.group_flags += ["--history-durability", "durable"]
        self.seed(action="pause", history_publication=True)
        self.ok("session.create", {**IDENTITY, "mutation_id": "create-session",
                                   "session_id": "trace", "title": "Trace"})
        expected = self.workspace_read("ticket.context", ticket_id="task")
        # Establish a complete index before testing reads during the paused history sync.
        search = self.workspace_read("search.query", text="Original", freshness="published")
        self.assertTrue(search["data"]["items"])
        params = {**IDENTITY, "mutation_id": "append", "session_id": "trace",
                  "events": [{"client_id": "event", "role": "assistant", "kind": "message",
                              "phase": "completed", "payload": {"kind": "inline", "bytes_base64": "aGk="}}]}
        self.arm.touch()
        with self.send("session.append", params, timeout=50) as writer:
            try:
                deadline = time.monotonic() + 10
                while not self.fired.exists():
                    self.assertLess(time.monotonic(), deadline, self.log.read_text())
                    time.sleep(.01)
                self.assertEqual(self.workspace_read("ticket.context", ticket_id="task"), expected)
                self.assertEqual(self.workspace_read("search.query", text="Original"), search)
                self.assertEqual(select.select([writer], [], [], 0)[0], [])
            finally:
                self.release.touch()
            receipt = self.result(response(writer))
        self.assertTrue(receipt["meta"]["durable"])
        self.stop()
        self.start()
        self.assertEqual(self.ok("session.append", params), receipt)
        self.assertEqual(self.workspace_read("session.get", session_id="trace")["data"]["through"], "1")

    def test_reads_queued_after_workspace_close_observe_closed_scope(self):
        self.seed(action="pause")
        self.arm.touch()
        with ExitStack() as sockets:
            writer = sockets.enter_context(self.send(
                "transaction.apply", {**IDENTITY, "operations": OPERATIONS}, timeout=50,
            ))
            self.wait_for_publish_boundary()
            try:
                closer = sockets.enter_context(self.send(
                    "workspace.close", {**IDENTITY, "mutation_id": "close"}, timeout=50,
                ))
                self.wait_for_queue_depth(1)
                reader = sockets.enter_context(self.send(
                    "ticket.context", {"workspace_id": "demo", "ticket_id": "task"}, timeout=50,
                ))
                self.wait_for_queue_depth(2)
                feed = sockets.enter_context(self.send(
                    "changes.read", {"workspace_id": "demo"}, timeout=50,
                ))
                self.wait_for_queue_depth(3)
                search = sockets.enter_context(self.send(
                    "search.query", {"workspace_id": "demo", "text": "Updated"}, timeout=50,
                ))
                self.wait_for_queue_depth(4)
                self.assertEqual(select.select([writer, closer, reader, search], [], [], 0)[0], [])
            finally:
                self.release.touch()
            committed = response(writer)
            self.assertIn("result", committed, committed)
            closed = response(closer)
            self.assertIn("result", closed, closed)
            self.kind(response(reader), "Workspace_closed")
            self.kind(response(feed), "Workspace_closed")
            self.kind(response(search), "Workspace_closed")
        for method, params in READS:
            self.kind(self.call(method, {"workspace_id": "demo", **params}), "Workspace_closed")
        self.ok("workspace.open", {**IDENTITY, "mutation_id": "reopen"})
        self.assert_committed_revision(committed["result"])
        found = self.workspace_read("search.query", text="Updated", freshness="published")
        self.assertEqual(found["meta"]["workspace_revision"], committed["result"]["meta"]["workspace_revision"])
        self.assertTrue(found["data"]["items"])

    def check_feed_window(self, first_method):
        self.seed(action="pause")
        first_params = {"workspace_id": "demo", "after": "0", "limit": "1"}
        self.arm.touch()
        with ExitStack() as sockets:
            def send(method, params):
                return sockets.enter_context(self.send(method, params, timeout=50))

            writer = send("transaction.apply", {**IDENTITY, "operations": OPERATIONS})
            self.wait_for_publish_boundary()
            try:
                if first_method == "changes.wait":
                    first_params.update(source="planning", timeout_ms="25000")
                page = self.ok(first_method, first_params)["data"]
                self.assertEqual([x["revision"] for x in page["items"]], ["1"])
                second_method = "changes.wait" if first_method == "changes.read" else "changes.read"
                params = {"workspace_id": "demo", "cursor": page["cursor"], "limit": "1"}
                if second_method == "changes.wait":
                    params["timeout_ms"] = "25000"
                observer = send(second_method, params)
                self.wait_for_queue_depth(1)
                history = send("changes.read", {"workspace_id": "demo", "source": "history"})
                self.wait_for_queue_depth(2)
                self.assertEqual(select.select([writer, observer, history], [], [], .05)[0], [])
            finally:
                self.release.touch()
            self.assertEqual(self.result(response(writer))["meta"]["workspace_revision"], "2")
            data = self.result(response(observer))["data"]
            self.assertEqual([x["revision"] for x in data["items"]], ["2"])
            self.assertEqual(self.result(response(history))["data"]["source"], "history")

    def test_direct_feed_uses_one_publication_slot(self):
        self.check_feed_window("changes.read")

    def test_wait_feed_uses_same_publication_slot(self):
        self.check_feed_window("changes.wait")

    def test_canceled_wait_releases_reservation_and_excess_read_keeps_fifo(self):
        self.seed(action="pause-twice")
        self.arm.touch()
        with ExitStack() as sockets:
            def send(method, params):
                return sockets.enter_context(self.send(method, params, timeout=50))

            first = send("transaction.apply", {**IDENTITY, "operations": OPERATIONS})
            self.wait_for_publish_boundary()
            try:
                self.assertEqual(self.workspace_read("changes.read")["data"]["through"], "1")
                second = send("comment.add", {
                    **IDENTITY, "mutation_id": "second", "target": TARGET, "body": "Next",
                })
                self.wait_for_queue_depth(1)
                with self.send("changes.wait", {
                    "workspace_id": "demo", "after": "1", "timeout_ms": "25000",
                }):
                    self.wait_for_queue_depth(2)
                self.wait_for_queue_depth(1)
                feed = send("changes.read", {"workspace_id": "demo", "after": "1"})
                self.wait_for_queue_depth(2)
                excess = send("changes.read", {"workspace_id": "demo", "after": "1"})
                self.wait_for_queue_depth(3)
                # Let the feed pacing interval expire before releasing the first commit.
                self.assertEqual(select.select([feed, excess], [], [], .05)[0], [])
                self.release.touch()
                self.wait_for_publish_boundary(second=True, sequence="3")
                self.assertEqual(self.result(response(first))["meta"]["workspace_revision"], "2")
                self.assertEqual(self.result(response(feed))["data"]["through"], "2")
                self.assertEqual(select.select([second, excess], [], [], .05)[0], [])
            finally:
                self.release.touch()
                self.second_release.touch()
            self.assertEqual(self.result(response(second))["meta"]["workspace_revision"], "3")
            self.assertEqual(self.result(response(excess))["data"]["through"], "3")

    def check_waiting_read(self, promote):
        self.promote = promote
        self.seed(action="pause-twice")
        self.arm.touch()
        with ExitStack() as sockets:
            def send(method, params):
                return sockets.enter_context(self.send(method, params, timeout=50))

            first = send("transaction.apply", {**IDENTITY, "operations": OPERATIONS})
            self.wait_for_publish_boundary()
            # The unrelated scope change forces the readers into FIFO during
            # the first commit. It finishes before the second commit starts.
            try:
                scope = send("workspace.create", {
                    **IDENTITY, "workspace_id": "other", "mutation_id": "other",
                    "name": "Other workspace", "root": str(self.root / "other"),
                })
                self.wait_for_queue_depth(1)
                second = send("comment.add", {
                    **IDENTITY, "mutation_id": "second", "comment_id": "second",
                    "target": TARGET, "body": "Second comment",
                })
                self.wait_for_queue_depth(2)
                readers = []
                for offset in range(2):
                    readers.append(send("ticket.list", {"workspace_id": "demo"}))
                    self.wait_for_queue_depth(3 + offset)
                time.sleep(.15)  # Make both reads older than the promotion threshold.
                self.release.touch()
                self.wait_for_publish_boundary(second=True, sequence="3")
                self.assertIn("result", response(first))
                self.assertIn("result", response(scope))
                if promote:
                    self.assertEqual(response(readers.pop(0))["result"]["meta"]["workspace_revision"], "2")
                self.assertEqual(select.select([second, *readers], [], [], .05)[0], [])
            finally:
                self.release.touch()
                self.second_release.touch()
            self.assertEqual(response(second)["result"]["meta"]["workspace_revision"], "3")
            for reader in readers:
                self.assertEqual(response(reader)["result"]["meta"]["workspace_revision"], "3")

    def test_promotes_only_one_old_read_during_next_commit(self):
        self.check_waiting_read(promote=True)

    def test_default_fifo_leaves_queued_reads_in_order(self):
        self.check_waiting_read(promote=False)

    def test_reads_complete_before_sync_and_see_new_revision_after_ack(self):
        self.check_interleaving(action="pause")

    def test_uncertain_sync_keeps_published_reads_and_fences_until_recovery(self):
        self.check_interleaving(action="pause-error")


def run_daemon_tests():
    global EXE, SHIM
    EXE = Path(sys.argv.pop(1)).resolve()
    SHIM = Path(sys.argv.pop(1)).resolve()
    unittest.main()


if __name__ == "__main__":
    run_daemon_tests()
