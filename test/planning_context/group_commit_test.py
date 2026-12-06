"""Check independently keyed planning writes that share durable publication."""

from contextlib import contextmanager, ExitStack
import hashlib
import json
import select
import signal
import time

from concurrent_commit_test import (
    FaultBoundary,
    IDENTITY,
    PlanningDaemonTestCase,
    TARGET,
    journal_frames,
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

    def assert_comments(self, revision, requests, *, workspace="demo"):
        params = {"workspace_id": workspace, "target": TARGET, "limit": "100",
                  "at_revision": str(revision)}
        items = []
        while True:
            comments = self.ok("comment.list", params)
            self.assertEqual(comments["meta"]["workspace_revision"], str(revision))
            items.extend(comments["data"]["items"])
            offset = comments["data"]["next_offset"]
            if offset is None:
                break
            params["offset"] = offset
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
                base_length = self.planning_segment().stat().st_size
                for depth, (method, params) in enumerate(requests, start=1):
                    clients.append(sockets.enter_context(self.send(method, params, timeout=50)))
                    self.wait_for_queue_depth(depth)
                self.release.touch()
                self.wait_for_publish_boundary(second=True, sequence=sequence)
                self.assert_comment_receipt(self.result(response(gate)), self.gate, 2)
                yield previous, clients, base_length
            finally:
                self.release.touch()
                self.second_release.touch()

    def assert_pending(self, clients):
        self.assertEqual(select.select(clients, [], [], .02)[0], [],
                         "a queued operation replied before group publication completed")

    def assert_group_members(self, frames, groups):
        self.assertEqual(
            [[json.loads(payload)["key"] for kind, _, payload in frame if kind == 1]
             for frame in frames],
            [[f'{request["actor_id"]}:{request["mutation_id"]}' for request in members]
             for members in groups],
        )

    def disk_group_receipts(self, previous, current, requests):
        # Successful members must occupy one physical frame, in FIFO order.
        frame = self.planning_frames()[-1]
        batches = [(digest, json.loads(payload)) for kind, digest, payload in frame if kind == 1]
        self.assertEqual(len(batches), len(requests))
        digest = previous["digest"]
        receipts = []
        first_sequence = int(previous["sequence"]) + 1
        for sequence, ((member_digest, transaction), request) in enumerate(
                zip(batches, requests), start=first_sequence):
            self.assertEqual(transaction["sequence"], str(sequence))
            self.assertEqual(transaction["previous"], digest)
            self.assertEqual(transaction["key"], f'{request["actor_id"]}:{request["mutation_id"]}')
            stored = transaction["response"]
            receipt = {
                "meta": {"workspace_revision": stored["workspace_revision"],
                         "durable": stored["durable"]},
                "data": stored["result"],
            }
            self.assertEqual(receipt["meta"], {"workspace_revision": str(sequence), "durable": True})
            receipts.append(receipt)
            digest = member_digest
        self.assertEqual(current["digest"], digest)
        return receipts

    def disk_receipts(self, previous, current, requests):
        receipts = self.disk_group_receipts(previous, current, requests)
        for sequence, (receipt, request) in enumerate(zip(receipts, requests),
                                                      start=int(previous["sequence"]) + 1):
            self.assert_comment_receipt(receipt, request, sequence)
        return receipts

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
        fourth = self.comment("fourth", reply_to_id=third["comment_id"])
        rejected = {**first, "mutation_id": "rejected", "body": "Duplicate comment ID"}
        conflicting = {**first, "body": "Conflicting request under the first key"}
        requests = [("comment.add", params)
                    for params in [first, second, rejected, first, conflicting, third, fourth]]
        with self.park_group(requests, sequence="4") as parked:
            previous, clients, _ = parked
            receipts = self.disk_receipts(previous, self.head(), [first, second])
            self.assert_comments(2, [self.gate])
            self.assert_pending(clients)
            self.second_release.touch()
            original = self.result(response(clients[0]))
            # A read started after the first acknowledgement includes the whole
            # group, even if the dependent requests beyond the rejection are slow.
            observed = self.workspace_read("comment.get", comment_id=second["comment_id"])
            self.assertGreaterEqual(int(observed["meta"]["workspace_revision"]), 4)
            self.assertEqual(observed["data"]["body"], second["body"])
            self.assertEqual(original, receipts[0])
            self.assertEqual(self.result(response(clients[1])), receipts[1])
            self.kind(response(clients[2]), "Conflict")
            self.assertEqual(self.result(response(clients[3])), original)
            self.kind(response(clients[4]), "Idempotency_conflict")
            for sequence, (client, member) in enumerate(zip(clients[5:], (third, fourth)), start=5):
                receipt = self.result(response(client))
                self.assert_comment_receipt(receipt, member, sequence)
                receipts.append(receipt)
        self.assert_group_members(self.planning_frames()[-2:], [[first, second], [third, fourth]])
        members = [*self.members, fourth]
        self.assert_comments(6, [self.gate, *members])
        self.assert_retries(members, receipts)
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
            previous, clients, _ = parked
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

    def test_writes_for_another_workspace_split_consecutive_groups(self):
        other_workspace = self.root / "other-workspace"
        other_segment = other_workspace / self.planning_segment().name
        self.seed("pause-twice", second_fault=FaultBoundary("file_sync", other_segment))
        scope = {**IDENTITY, "workspace_id": "other"}
        self.ok("workspace.create", {
            **scope, "mutation_id": "other-workspace", "name": "Other",
            "root": str(other_workspace),
        })
        self.ok("ticket.create", {
            **scope, "mutation_id": "seed", "ticket_id": "task", "title": "Other task",
        })
        first, second, third = self.members
        fourth = self.comment("fourth", reply_to_id=third["comment_id"])
        other_members = [{**member, "workspace_id": "other", "body": f'Other {member["body"]}'}
                         for member in (first, second)]
        members = [first, second, *other_members, third, fourth]
        requests = [("comment.add", member) for member in members]
        with self.park_group(requests, sequence="4") as parked:
            previous, clients, _ = parked
            receipts = self.disk_receipts(previous, self.head(), [first, second])
            self.assertEqual([self.result(response(client)) for client in clients[:2]], receipts)
            self.assert_pending(clients[2:])
            self.assert_comments(4, [self.gate, first, second])
            self.assert_comments(1, [], workspace="other")
            self.second_release.touch()
            replies = [self.result(response(client)) for client in clients[2:]]
            for sequence, member, receipt in zip((2, 3, 5, 6), members[2:], replies):
                self.assert_comment_receipt(receipt, member, sequence)
        self.assert_group_members(self.planning_frames()[-2:], [[first, second], [third, fourth]])
        other_frames = list(journal_frames(other_segment.read_bytes()))
        self.assert_group_members(other_frames[-1:], [other_members])
        self.assert_comments(3, other_members, workspace="other")
        self.assert_comments(6, [self.gate, *self.members, fourth])
        self.assert_retries(members, [*receipts, *replies])

    def test_group_limit_preserves_remaining_and_disconnected_receipts(self):
        self.seed("pause-twice")
        comment_ids = ["gate", *(f"member-{number:02d}" for number in range(1, 68))]
        members = [self.comment(member, reply_to_id=previous,
                                actor_id="owner" if index % 2 else "other")
                   for index, (previous, member) in enumerate(zip(comment_ids, comment_ids[1:]))]
        requests = [("comment.add", member) for member in members]
        requests.extend([
            ("comment.add", members[0]),
            ("workspace.close", {**IDENTITY, "mutation_id": "close"}),
            ("comment.list", {"workspace_id": "demo", "target": TARGET}),
        ])
        with self.park_group(requests, sequence="66") as parked:
            previous, clients, _ = parked
            receipts = self.disk_receipts(previous, self.head(), members[:64])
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
        self.assert_comments(69, [self.gate, *members])
        self.assert_retries(members, receipts)

    def test_fifty_members_share_one_barrier_and_preserve_pinned_reads(self):
        self.trace_syncs = True
        self.seed("pause-twice")
        nodes = ["gate", *(f"burst-{number:02d}" for number in range(1, 51))]
        members = [self.comment(member, reply_to_id=previous)
                   for previous, member in zip(nodes, nodes[1:])]
        requests = [("comment.add", member) for member in members]
        with self.park_group(requests, sequence="52") as parked:
            previous, clients, _ = parked
            expected = self.disk_receipts(previous, self.head(), members)
            self.assert_comments(2, [self.gate])
            pin = self.workspace_read("ticket.list", at_revision="2", limit="1")
            self.assertEqual(pin["meta"]["workspace_revision"], "2")
            self.assertEqual(self.sync_trace.read_text().splitlines(),
                             [f"file_sync {self.planning_segment()}"])
            self.assert_pending(clients)
            self.second_release.touch()
            self.assertEqual([self.result(response(client)) for client in clients], expected)
        self.assertEqual(self.sync_trace.read_text().splitlines(),
                         [f"file_sync {self.planning_segment()}"] * 2)
        self.assert_comments(52, [self.gate, *members])
        self.kind(self.call("ticket.list", {"workspace_id": "demo", "at_revision": "2"}), "Conflict")
        self.stop()
        self.start()
        self.assert_comments(52, [self.gate, *members])
        self.assert_retries(members, expected)

    def test_configured_group_exceeds_default_and_reopens_without_tuning(self):
        self.group_flags = ["--planning-group-max-writes", "160",
                            "--planning-group-max-transaction-bytes", "8388608",
                            "--planning-group-max-bytes", "41943040"]
        self.trace_syncs = True
        self.seed("pause-twice")
        nodes = ["gate", *(f"configured-{number:03d}" for number in range(1, 161))]
        actors = ("owner", "other", "third")
        members = [self.comment(member, reply_to_id=previous,
                                actor_id=actors[index % len(actors)])
                   for index, (previous, member) in enumerate(zip(nodes, nodes[1:]))]
        requests = [("comment.add", member) for member in members]
        with self.park_group(requests, sequence="162") as parked:
            previous, clients, _ = parked
            receipts = self.disk_receipts(previous, self.head(), members)
            self.assert_pending(clients)
            self.second_release.touch()
            self.assertEqual([self.result(response(client)) for client in clients], receipts)
        self.assertEqual(self.sync_trace.read_text().splitlines(),
                         [f"file_sync {self.planning_segment()}"] * 2)
        self.stop()
        self.group = False
        self.group_flags = []
        self.start()
        self.assert_comments(162, [self.gate, *members])
        self.assert_retries(members, receipts)

    def test_configured_transaction_budget_splits_adjacent_writes(self):
        limit = 2600
        self.group_flags = ["--planning-group-max-transaction-bytes", str(limit)]
        self.seed("pause-twice")
        first, second = [self.comment(member, body="x" * 1400) for member in ("long-a", "long-b")]
        third = self.comment("after-overflow", reply_to_id=second["comment_id"])
        fourth = self.comment("after-third", reply_to_id=third["comment_id"])
        members = [first, second, third, fourth]
        requests = [("comment.add", member) for member in members]
        with self.park_group(requests, sequence="3") as parked:
            previous, clients, _ = parked
            first_receipt, = self.disk_receipts(previous, self.head(), [first])
            self.assert_pending(clients)
            self.second_release.touch()
            receipts = [self.result(response(client)) for client in clients]
            self.assertEqual(receipts[0], first_receipt)
            for sequence, (member, receipt) in enumerate(zip(members, receipts), start=3):
                self.assert_comment_receipt(receipt, member, sequence)
        frames = self.planning_frames()[-3:]
        self.assert_group_members(frames, [[first], [second], [third, fourth]])
        sizes = []
        for frame in frames[:2]:
            (kind, _, payload), = frame
            self.assertEqual(kind, 1)
            self.assertLessEqual(len(payload), limit)
            sizes.append(len(payload))
        self.assertGreater(sum(sizes), limit)
        self.assert_retries(members, receipts)

    def test_configured_total_budget_includes_inline_blob_bytes(self):
        limit = 6000
        self.group_flags = ["--planning-group-max-bytes", str(limit)]
        self.seed("pause-twice")
        members = [{**IDENTITY, "mutation_id": resource, "resource_id": resource,
                    "expected_revision": "0", "title": "Document", "text": content * 3200}
                   for resource, content in [("budget-one", "a"), ("budget-two", "b")]]
        requests = [("resource.put_text", member) for member in members]
        with self.park_group(requests, sequence="3") as parked:
            previous, clients, _ = parked
            first_receipt, = self.disk_group_receipts(previous, self.head(), members[:1])
            self.assert_pending(clients)
            self.second_release.touch()
            self.assertEqual(self.result(response(clients[0])), first_receipt)
            second_receipt = self.result(response(clients[1]))
            self.assertEqual(second_receipt["meta"], {"workspace_revision": "4", "durable": True})
        transaction_bytes, blob_bytes = 0, 0
        for frame in self.planning_frames()[-2:]:
            [(batch_kind, _, batch), (blob_kind, _, blob)] = frame
            self.assertEqual((batch_kind, blob_kind), (1, 2))
            self.assertLessEqual(len(batch) + len(blob), limit)
            transaction_bytes += len(batch)
            blob_bytes += len(blob)
        self.assertLess(transaction_bytes, limit)
        self.assertGreater(transaction_bytes + blob_bytes, limit)
        for member, receipt in zip(members, [first_receipt, second_receipt]):
            self.assertEqual(self.ok("resource.put_text", member), receipt)

    def test_mixed_group_persists_distinct_resource_bytes_and_exact_receipts(self):
        self.seed("pause-twice")
        original, updated = "First version", "Second version"

        def put(mutation, resource, revision, value):
            return "resource.put_text", {
                **IDENTITY, "mutation_id": mutation, "resource_id": resource,
                "expected_revision": revision, "title": "Document", "text": value,
            }

        requests = [put("doc-one", "doc", "0", original),
                    ("comment.add", self.members[0]),
                    put("doc-two", "doc", "1", updated),
                    put("copy", "copy", "0", original)]
        digests = {hashlib.sha256(value.encode()).hexdigest(): value.encode()
                   for value in (original, updated)}
        with self.park_group(requests, sequence="6") as parked:
            previous, clients, _ = parked
            expected = self.disk_group_receipts(previous, self.head(),
                                                [params for _, params in requests])
            frame = self.planning_frames()[-1]
            blobs = [(digest, payload) for kind, digest, payload in frame if kind == 2]
            self.assertEqual(len(blobs), 2)
            self.assertEqual(dict(blobs), digests)
            hashes = [json.loads(payload)["request_hash"] for kind, _, payload in frame if kind == 1]
            self.assert_pending(clients)
            self.second_release.touch()
            self.assertEqual([self.result(response(client)) for client in clients], expected)
        self.stop()
        self.start()
        for version, value in [("1", original), ("2", updated)]:
            body = self.workspace_read("resource.read", resource_id="doc", version=version)
            self.assertEqual(body["data"]["text"], value)
        copy = self.workspace_read("resource.read", resource_id="copy")
        self.assertEqual(copy["data"]["text"], original)
        published = self.planning_segment().read_bytes()
        for (method, params), expected_receipt, request_hash in zip(requests, expected, hashes):
            self.assertEqual(self.ok(method, params), expected_receipt)
            stored = self.ok("workspace.receipt", self.receipt_identity(params))["data"]
            self.assertEqual(stored, {"status": "committed", "response": expected_receipt,
                                      "request_hash": request_hash})
        self.assertEqual(self.planning_segment().read_bytes(), published)
        destination = self.root / "export"
        job = self.ok("workspace.export", {
            **IDENTITY, "mutation_id": "export", "destination": str(destination),
        })["data"]
        deadline = time.monotonic() + 10
        while True:
            progress = self.ok("export.get", {"job_id": job["job_id"]})["data"]
            if progress["status"] == "completed":
                break
            self.assertEqual(progress["status"], "running", progress)
            self.assertLess(time.monotonic(), deadline)
            time.sleep(.01)
        self.assertTrue(self.ok("export.verify", {"directory": str(destination)})["data"]["verified"])
        for digest, payload in digests.items():
            self.assertEqual((destination / "portable" / "blobs" / digest).read_bytes(), payload)

    def check_fault(self, fault, *, full_frame, kill=False, torn=False, queued_retries=False):
        self.seed("pause-twice" if kill else "pause-then-error", second_fault=fault)
        requests = [("comment.add", member) for member in self.members]
        if queued_retries:
            first = self.members[0]
            conflicting = {**first, "body": "Different content under the uncertain key"}
            requests.extend(("comment.add", member) for member in (first, conflicting, self.gate))
        with self.park_group(requests, sequence="5" if full_frame else "2") as parked:
            previous, clients, base_length = parked
            self.assert_comments(2, [self.gate])
            self.assert_pending(clients)
            if full_frame:
                saved = self.disk_receipts(previous, self.head(), self.members)
            else:
                self.assertEqual(self.planning_segment().stat().st_size, base_length)
            if torn:
                # A short extension beyond a verified frame represents the
                # persisted prefix of the new frame, never a complete receipt.
                with self.planning_segment().open("r+b") as file:
                    file.truncate(base_length + 60)
            if kill:
                daemon = self.daemon
                self.stop()
                self.assertEqual(daemon.returncode, -signal.SIGKILL)
                for client in clients:
                    with self.assertRaises((EOFError, ConnectionResetError)):
                        response(client)
            else:
                self.second_release.touch()
                for client in clients[:len(self.members)]:
                    self.kind(response(client), "Outcome_unknown")
                if queued_retries:
                    duplicate, conflict, prior = clients[len(self.members):]
                    self.kind(response(duplicate), "Outcome_unknown")
                    self.kind(response(conflict), "Outcome_unknown")
                    self.assert_comment_receipt(self.result(response(prior)), self.gate, 2)
                self.assert_comments(2, [self.gate])
                for member in self.members:
                    self.kind(self.call("workspace.receipt", self.receipt_identity(member)),
                              "Outcome_unknown")
                self.kind(self.call("comment.add", self.comment("fenced")), "Outcome_unknown")
                self.stop()
        self.start()
        committed = full_frame and not torn
        sequence = 5 if committed else 2
        self.assertEqual(self.head()["sequence"], str(sequence))
        self.assert_comments(sequence, [self.gate, *self.members] if committed else [self.gate])
        if not committed:
            self.assertEqual(self.planning_segment().stat().st_size, base_length)
            for member in self.members:
                self.assert_receipt_absent(member)
            saved = [self.ok("comment.add", member) for member in self.members]
            for sequence, (member, receipt) in enumerate(zip(self.members, saved), start=3):
                self.assert_comment_receipt(receipt, member, sequence)
        self.assert_retries(self.members, saved)
        self.assert_comments(5, [self.gate, *self.members])

    def test_write_error_before_segment_keeps_group_uncommitted(self):
        self.check_fault(FaultBoundary("write", self.planning_segment()), full_frame=False)

    def test_write_error_after_full_frame_recovers_every_receipt(self):
        self.check_fault(FaultBoundary("write", self.planning_segment(), when="after"),
                         full_frame=True)

    def test_sync_error_fences_then_recovers_every_receipt(self):
        self.check_fault(FaultBoundary("file_sync", self.planning_segment()),
                         full_frame=True, queued_retries=True)

    def test_kill_before_write_keeps_group_uncommitted(self):
        self.check_fault(FaultBoundary("write", self.planning_segment()), full_frame=False, kill=True)

    def test_kill_with_torn_frame_keeps_group_uncommitted(self):
        self.check_fault(FaultBoundary("file_sync", self.planning_segment()),
                         full_frame=True, kill=True, torn=True)

    def test_kill_after_sync_recovers_every_receipt(self):
        # The first barrier pauses before the gate writer syncs this same file.
        # Its successful return is the first after-sync hook. The second is the group.
        self.check_fault(FaultBoundary("file_sync", self.planning_segment(), when="after", occurrence=2),
                         full_frame=True, kill=True)



if __name__ == "__main__":
    run_daemon_tests()
