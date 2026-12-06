"""Check independently keyed planning writes that share durable publication."""

from contextlib import contextmanager, ExitStack
import hashlib
import json
import select
import signal

from concurrent_commit_test import (
    FaultBoundary,
    IDENTITY,
    PlanningDaemonTestCase,
    TARGET,
    response,
    run_daemon_tests,
)


class GroupedCommitTest(PlanningDaemonTestCase):
    def setUp(self):
        super().setUp()
        self.group = True
        self.gate = self.comment("gate")
        self.members = [
            self.comment("first"),
            self.comment("second", reply_to_id="first"),
            self.comment("third", reply_to_id="second"),
        ]

    @staticmethod
    def comment(comment_id, **params):
        return {
            **IDENTITY, "mutation_id": comment_id, "comment_id": comment_id,
            "target": TARGET, "body": f"Comment {comment_id}", **params,
        }

    @staticmethod
    def receipt_identity(request):
        return {name: request[name] for name in IDENTITY}

    def assert_comment_receipt(self, receipt, request, sequence):
        self.assertEqual(receipt["meta"], {"workspace_revision": str(sequence), "durable": True})
        self.assertEqual(receipt["data"], {
            "comment_id": request["comment_id"], "sequence": str(sequence), "revision": "1",
        })

    def assert_comments(self, revision, requests):
        comments = self.workspace_read("comment.list", target=TARGET)
        self.assertEqual(comments["meta"]["workspace_revision"], str(revision))
        items = comments["data"]["items"]
        self.assertEqual(len(items), len(requests))
        self.assertEqual(
            {item["comment_id"]: (item["body"], item["reply_to_comment_id"]) for item in items},
            {request["comment_id"]: (request["body"], request.get("reply_to_id"))
             for request in requests},
        )

    @contextmanager
    def park_group(self, requests, *, sequence):
        # Park a singleton to populate the real daemon queue without relying on
        # simultaneous client starts or on an intentional group formation delay.
        self.arm.touch()
        with ExitStack() as sockets:
            gate = sockets.enter_context(self.send("comment.add", self.gate, timeout=50))
            clients = []
            try:
                self.wait_for_publish_boundary()
                previous = self.head()
                for depth, (method, params) in enumerate(requests, start=1):
                    clients.append(sockets.enter_context(self.send(method, params, timeout=50)))
                    self.wait_for_queue_depth(depth)
                self.release.touch()
                self.wait_for_publish_boundary(second=True, sequence=sequence)
                self.assert_comment_receipt(self.result(response(gate)), self.gate, 2)
                yield previous, clients
            finally:
                self.release.touch()
                self.second_release.touch()

    def assert_pending(self, clients):
        self.assertEqual(select.select(clients, [], [], .02)[0], [],
                         "a queued operation replied before group publication completed")

    def disk_receipts(self, previous, current, requests):
        digest = current["digest"]
        receipts = []
        keys = set()
        for sequence, request in reversed(list(enumerate(requests, start=3))):
            path = self.workspace / "transactions" / f"{sequence:012d}-{digest}.json"
            payload = path.read_bytes()
            self.assertEqual(hashlib.sha256(payload).hexdigest(), digest)
            transaction = json.loads(payload)
            self.assertEqual(transaction["sequence"], str(sequence))
            keys.add(transaction["key"])
            stored = transaction["response"]
            receipt = {
                "meta": {"workspace_revision": stored["workspace_revision"],
                         "durable": stored["durable"]},
                "data": stored["result"],
            }
            self.assert_comment_receipt(receipt, request, sequence)
            receipts.append(receipt)
            digest = transaction["previous"]
        self.assertEqual(digest, previous["digest"])
        self.assertEqual(len(keys), len(requests))
        return list(reversed(receipts))

    def assert_retries(self, requests, expected):
        self.assertEqual(len(requests), len(expected))
        head = self.head()
        for request, receipt in zip(requests, expected):
            identity = self.receipt_identity(request)
            stored = self.ok("workspace.receipt", identity)["data"]
            self.assertEqual(stored["status"], "committed")
            self.assertEqual(stored["response"], receipt)
            self.assertEqual(self.ok("comment.add", request), receipt)
            self.kind(self.call("comment.add", {**request, "body": "Changed payload"}),
                      "Idempotency_conflict")
        self.assertEqual(self.head(), head)

    def assert_receipt_absent(self, request):
        self.assertEqual(self.ok("workspace.receipt", self.receipt_identity(request))["data"],
                         {"status": "absent"})

    def test_group_publishes_individual_receipts_after_final_sync(self):
        self.seed("pause-twice")
        first, second, third = self.members
        rejected = {**first, "mutation_id": "rejected", "body": "Duplicate comment ID"}
        conflicting = {**first, "body": "Conflicting request under the first key"}
        requests = [("comment.add", params)
                    for params in [first, second, rejected, first, conflicting, third]]
        with self.park_group(requests, sequence="4") as parked:
            previous, clients = parked
            receipts = self.disk_receipts(previous, self.head(), [first, second])
            self.assert_comments(2, [self.gate])
            self.assert_pending(clients)
            self.second_release.touch()
            original = self.result(response(clients[0]))
            # A read started after the first acknowledgement includes the whole
            # group, even if the dependent request beyond the rejection is slow.
            observed = self.workspace_read("comment.get", comment_id=second["comment_id"])
            self.assertGreaterEqual(int(observed["meta"]["workspace_revision"]), 4)
            self.assertEqual(observed["data"]["body"], second["body"])
            self.assertEqual(original, receipts[0])
            self.assertEqual(self.result(response(clients[1])), receipts[1])
            self.kind(response(clients[2]), "Conflict")
            self.assertEqual(self.result(response(clients[3])), original)
            self.kind(response(clients[4]), "Idempotency_conflict")
            third_receipt = self.result(response(clients[5]))
            self.assert_comment_receipt(third_receipt, third, 5)
        self.assert_comments(5, [self.gate, *self.members])
        self.assert_retries(self.members, [*receipts, third_receipt])
        self.assert_receipt_absent(rejected)

    def check_barriers(self, *, promote):
        self.promote = promote
        self.seed("pause-twice")
        first, second, third = self.members
        after_close = self.comment("after-close")
        requests = [
            ("comment.add", first),
            ("comment.add", second),
            ("workspace.receipt", self.receipt_identity(third)),
            ("comment.add", third),
            ("workspace.close", {**IDENTITY, "mutation_id": "close"}),
            ("ticket.context", {"workspace_id": "demo", "ticket_id": "task"}),
            ("comment.add", after_close),
        ]
        with self.park_group(requests, sequence="4") as parked:
            previous, clients = parked
            receipts = self.disk_receipts(previous, self.head(), [first, second])
            self.assert_pending(clients)
            self.second_release.touch()
            self.assertEqual(self.result(response(clients[0])), receipts[0])
            self.assertEqual(self.result(response(clients[1])), receipts[1])
            self.assertEqual(self.result(response(clients[2]))["data"], {"status": "absent"})
            third_receipt = self.result(response(clients[3]))
            self.assert_comment_receipt(third_receipt, third, 5)
            self.result(response(clients[4]))
            self.kind(response(clients[5]), "Workspace_closed")
            self.kind(response(clients[6]), "Workspace_closed")
        self.ok("workspace.open", {**IDENTITY, "mutation_id": "reopen"})
        self.assert_comments(5, [self.gate, *self.members])
        self.assert_retries(self.members, [*receipts, third_receipt])

    def test_fifo_receipt_and_scope_barriers(self):
        self.check_barriers(promote=False)

    def test_fifo_receipt_and_scope_barriers_with_read_promotion(self):
        self.check_barriers(promote=True)

    def test_group_limit_preserves_remaining_and_disconnected_receipts(self):
        self.seed("pause-twice")
        comment_ids = ["gate", *(f"member-{number:02d}" for number in range(1, 20))]
        members = [self.comment(member, reply_to_id=previous)
                   for previous, member in zip(comment_ids, comment_ids[1:])]
        requests = [("comment.add", member) for member in members]
        requests.extend([
            ("comment.add", members[0]),
            ("workspace.close", {**IDENTITY, "mutation_id": "close"}),
            ("comment.list", {"workspace_id": "demo", "target": TARGET}),
        ])
        with self.park_group(requests, sequence="18") as parked:
            previous, clients = parked
            receipts = self.disk_receipts(previous, self.head(), members[:16])
            self.assert_pending(clients)
            disconnected = 8
            clients[disconnected].close()
            self.second_release.touch()
            for offset, (client, member) in enumerate(zip(clients, members)):
                if offset == disconnected:
                    continue
                receipt = self.result(response(client))
                if offset < len(receipts):
                    self.assertEqual(receipt, receipts[offset])
                else:
                    self.assert_comment_receipt(receipt, member, offset + 3)
                    receipts.append(receipt)
            retry, closer, reader = clients[len(members):]
            self.assertEqual(self.result(response(retry)), receipts[0])
            self.result(response(closer))
            self.kind(response(reader), "Workspace_closed")
        self.ok("workspace.open", {**IDENTITY, "mutation_id": "reopen"})
        self.assert_comments(21, [self.gate, *members])
        self.assert_retries(members, receipts)

    def check_fault(self, fault, *, published, kill=False, failure_kind="Outcome_unknown"):
        self.seed("pause-twice" if kill else "pause-then-error", second_fault=fault)
        requests = [("comment.add", member) for member in self.members]
        sequence = "5" if published else "2"
        with self.park_group(requests, sequence=sequence) as parked:
            previous, clients = parked
            self.assert_comments(2, [self.gate])
            self.assert_pending(clients)
            if published:
                saved = self.disk_receipts(previous, self.head(), self.members)
            elif fault.phase == "rename":
                # The pre-rename failure must occur with the entire candidate
                # chain installed and the old HEAD still authoritative.
                [staged_head] = self.workspace.glob("HEAD.json.tmp-*")
                candidate = json.loads(staged_head.read_text())
                self.assertEqual(candidate["sequence"], "5")
                self.disk_receipts(previous, candidate, self.members)
            if kill:
                daemon = self.daemon
                self.stop()
                self.assertEqual(daemon.returncode, -signal.SIGKILL)
                for client in clients:
                    with self.assertRaises((EOFError, ConnectionResetError)):
                        response(client)
            else:
                self.second_release.touch()
                for client in clients:
                    self.kind(response(client), failure_kind)
                self.assert_comments(2, [self.gate])
                if failure_kind == "Outcome_unknown":
                    for member in self.members:
                        self.kind(self.call("workspace.receipt", self.receipt_identity(member)),
                                  "Outcome_unknown")
                    self.kind(self.call("comment.add", self.comment("fenced")), "Outcome_unknown")
                else:
                    for member in self.members:
                        self.assert_receipt_absent(member)
                self.stop()
        self.start()
        self.assertEqual(self.head()["sequence"], sequence)
        self.assert_comments(int(sequence), [self.gate, *self.members] if published else [self.gate])
        if not published:
            for member in self.members:
                self.assert_receipt_absent(member)
            saved = [self.ok("comment.add", member) for member in self.members]
            for sequence, (member, receipt) in enumerate(zip(self.members, saved), start=3):
                self.assert_comment_receipt(receipt, member, sequence)
        self.assert_retries(self.members, saved)
        self.assert_comments(5, [self.gate, *self.members])

    def test_member_file_sync_error_keeps_group_uncommitted(self):
        self.check_fault(FaultBoundary("file_sync", self.workspace / "transactions",
                                       occurrence=2, exact=False),
                         published=False, failure_kind="Storage_unavailable")

    def test_transaction_directory_sync_error_keeps_group_uncommitted(self):
        self.check_fault(FaultBoundary("directory_sync", self.workspace / "transactions",
                                       occurrence=2),
                         published=False, failure_kind="Storage_unavailable")

    def test_rename_error_before_head_keeps_group_uncommitted(self):
        self.check_fault(FaultBoundary("rename", self.workspace / "HEAD.json"), published=False)

    def test_rename_error_after_head_recovers_every_receipt(self):
        self.check_fault(FaultBoundary("rename", self.workspace / "HEAD.json", when="after"),
                         published=True)

    def test_final_directory_sync_error_recovers_every_receipt(self):
        self.check_fault(FaultBoundary("directory_sync", self.workspace, occurrence=2),
                         published=True)

    def test_kill_before_head_keeps_group_uncommitted(self):
        self.check_fault(FaultBoundary("rename", self.workspace / "HEAD.json"),
                         published=False, kill=True)

    def test_kill_after_head_recovers_every_receipt(self):
        self.check_fault(FaultBoundary("rename", self.workspace / "HEAD.json", when="after"),
                         published=True, kill=True)



if __name__ == "__main__":
    run_daemon_tests()
