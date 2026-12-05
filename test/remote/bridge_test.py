"""The credential bridge serves one authorized frame on a real Unix daemon."""

import json
import errno
import os
from pathlib import Path
import resource
import signal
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
GREETING = {"workgraph_ssh": "1", "authority": "test-authority"}


def encode(value):
    payload = json.dumps(value, separators=(",", ":")).encode()
    return struct.pack(">I", len(payload)) + payload


def decode(stream):
    (size,) = struct.unpack(">I", stream.read(4))
    payload = stream.read(size)
    assert len(payload) == size
    return json.loads(payload)


def request(method, **params):
    return dict(jsonrpc="2.0", workgraph_api="0.7", id="offline-request", method=method, params=params)


class BridgeTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="wg-bridge-", dir="/tmp")
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.address = self.root / "socket"
        self.profile = self.root / "profile.json"
        self.log = (self.root / "daemon.log").open("w+")
        self.addCleanup(self.log.close)
        self.daemon = subprocess.Popen(
            [EXE, "serve", self.root / "registry", self.address],
            stdout=self.log, stderr=self.log,
        )
        self.addCleanup(self.stop)
        deadline = time.monotonic() + 15
        while not is_listening(self.address):
            if self.daemon.poll() is not None or time.monotonic() > deadline:
                self.log.seek(0)
                self.fail(self.log.read())
            time.sleep(.01)
        for workspace in ("mine", "other"):
            self.local("workspace.create", workspace_id=workspace, actor_id="operator",
                       mutation_id="create-" + workspace, root=str(self.root / workspace),
                       name=workspace)
        self.methods = [
            "initialize", "workspace.get", "workspace.receipt", "ticket.create", "ticket.list",
            "transaction.apply", "transaction.preflight", "request.list", "inbox.read",
            "inbox.ack", "request.accept",
        ]
        self.write_profile(self.methods)

    def stop(self):
        if self.daemon.poll() is None:
            self.daemon.terminate()
            self.daemon.wait(15)

    def write_profile(self, methods, *, admin=False):
        self.profile.write_text(json.dumps(dict(
            socket=str(self.address), authority="test-authority",
            workspace_id="mine", actor_id="worker", admin=admin, methods=methods,
        )))
        self.profile.chmod(0o600)

    def local(self, method, **params):
        result = subprocess.run(
            [EXE, "call", self.address, method, json.dumps(params)],
            capture_output=True, timeout=15,
        )
        self.assertEqual(result.returncode, 0, result)
        return json.loads(result.stdout)["result"]

    def call(self, value, *, command="workgraph-rpc-v1 test-authority", discard_reply=False):
        env = dict(os.environ, SSH_ORIGINAL_COMMAND=command)
        with subprocess.Popen([EXE, "remote-stdio", self.profile], env=env,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE) as bridge:
            if command != "workgraph-rpc-v1 test-authority":
                stdout, stderr = bridge.communicate(timeout=15)
                self.assertEqual(bridge.returncode, 1)
                self.assertEqual(stdout, b"")
                self.assertIn(b"Blocked", stderr)
                return None
            self.assertEqual(decode(bridge.stdout), GREETING)
            bridge.stdin.write(encode(value))
            bridge.stdin.flush()
            if discard_reply:
                # Wait for the durable receipt through a separate connection and
                # never consume the reply from the original connection.
                deadline = time.monotonic() + 15
                while time.monotonic() < deadline:
                    receipt = self.local("workspace.receipt", **{
                        field: value["params"][field]
                        for field in ("workspace_id", "actor_id", "mutation_id")
                    })["data"]
                    if receipt["status"] != "absent":
                        return receipt
                    time.sleep(.01)
                self.fail("missing durable receipt")
            response = decode(bridge.stdout)
            self.assertEqual(bridge.wait(timeout=15), 0, bridge.stderr.read())
            self.assertEqual(response["id"], value["id"])
            return response

    def rejects(self, method, **params):
        result = self.call(request(method, **params))
        self.assertEqual(result["error"]["data"]["kind"], "Blocked", result)

    def test_grants_and_wrapper_boundaries(self):
        self.assertIn("result", self.call(request("initialize")))
        self.assertIn("result", self.call(request("workspace.get", workspace_id="mine")))
        self.rejects("workspace.get", workspace_id="other")
        self.rejects("workspace.receipt", workspace_id="mine", actor_id="operator",
                     mutation_id="create-mine")
        self.rejects("ticket.create", workspace_id="mine", actor_id="spoof",
                     mutation_id="forged", title="Fails")
        self.rejects("daemon.health")
        self.rejects("daemon.shutdown")
        self.rejects("workspace.export", workspace_id="mine", actor_id="worker",
                     mutation_id="export", destination=str(self.root / "unexpected"))
        self.assertFalse((self.root / "unexpected").exists())
        for method in ("transaction.preflight", "transaction.apply"):
            scope = dict(workspace_id="mine", actor_id="worker")
            if method == "transaction.apply":
                scope["mutation_id"] = "batch"
            permitted = dict(method="ticket.create", params=dict(ticket_id="ok", title="OK"))
            denied = dict(method="comment.add", params=dict(
                target=dict(kind="ticket", id="ok"), body="Denied",
            ))
            self.rejects(method, operations=[permitted, denied], **scope)
            self.rejects(method, operations=[permitted, dict(method="inbox.ack", params=dict(
                consumer_id="client", notification_ids=["1"],
                recipient=dict(kind="actor", id="other"),
            ))], **scope)
            self.rejects(method, operations=[permitted, dict(method="request.accept", params=dict(
                request_id="test", expected_revision="1", recipient=dict(kind="run", id="foreign"),
            ))], **scope)
            self.assertIn("result", self.call(request(method, operations=[permitted], **scope)))
        for kind, recipient in (("actor", "other"), ("run", "another-run")):
            self.rejects("inbox.read", workspace_id="mine", consumer_id="client",
                         recipient=dict(kind=kind, id=recipient))
        self.assertIn("result", self.call(request(
            "inbox.read", workspace_id="mine", consumer_id="client",
            recipient=dict(kind="actor", id="worker"),
        )))
        self.call(request("initialize"), command="workgraph-rpc-v1 wrong-authority")
        self.call(request("initialize"), command="id")

    def test_admin_and_unsafe_profile(self):
        self.rejects("workspace.close", workspace_id="mine", actor_id="worker", mutation_id="close")
        for name, admin in (("workspace.close", False), ("daemon.shutdown", True),
                            ("workspace.export", True), ("template.instantiate", True)):
            with self.subTest(method=name, admin=admin):
                self.write_profile([name], admin=admin)
                result = subprocess.run(
                    [EXE, "remote-stdio", self.profile],
                    env=dict(os.environ, SSH_ORIGINAL_COMMAND="workgraph-rpc-v1 test-authority"),
                    capture_output=True, timeout=15,
                )
                self.assertEqual(result.returncode, 1, result)
                self.assertEqual(result.stdout, b"")
        self.write_profile(["workspace.close", "workspace.open"], admin=True)
        self.rejects("workspace.close", workspace_id="other", actor_id="worker", mutation_id="close")
        self.rejects("workspace.close", workspace_id="mine", actor_id="fake", mutation_id="close")
        for name in ("close", "open"):
            reply = self.call(request("workspace." + name, workspace_id="mine",
                                      actor_id="worker", mutation_id=name))
            self.assertTrue(reply["result"]["meta"]["durable"], reply)

    def test_profile_requires_private_write_access(self):
        self.profile.chmod(0o664)
        rejected = subprocess.run(
            [EXE, "remote-stdio", self.profile],
            env=dict(os.environ, SSH_ORIGINAL_COMMAND="workgraph-rpc-v1 test-authority"),
            capture_output=True, timeout=15,
        )
        self.assertEqual(rejected.returncode, 1, rejected)
        self.assertEqual(rejected.stdout, b"")

    def test_exact_retry_after_discarded_reply(self):
        operation = request("ticket.create", workspace_id="mine", actor_id="worker",
                            mutation_id="retry", ticket_id="one", title="Committed once")
        first = self.call(operation, discard_reply=True)
        recovered = self.call(operation)
        self.assertEqual(recovered["result"], first["response"])
        items = self.local("ticket.list", workspace_id="mine")["data"]["items"]
        self.assertEqual([item["ticket_id"] for item in items], ["one"])

    def test_client_waits_briefly_for_a_recognized_full_backlog(self):
        # Darwin clips the listen backlog. Linux can use the daemon's full limit.
        max_peers = 2048
        soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        if soft != resource.RLIM_INFINITY and soft < max_peers + 64:
            target = max_peers + 64 if hard == resource.RLIM_INFINITY else min(hard, max_peers + 64)
            if target > soft:
                resource.setrlimit(resource.RLIMIT_NOFILE, (target, hard))
                self.addCleanup(resource.setrlimit, resource.RLIMIT_NOFILE, (soft, hard))
        sockets = []
        os.kill(self.daemon.pid, signal.SIGSTOP)
        try:
            for _ in range(max_peers):
                connection = socket.socket(socket.AF_UNIX)
                sockets.append(connection)
                connection.setblocking(False)
                error = connection.connect_ex(str(self.address))
                if error:
                    self.assertIn(error, (errno.EAGAIN, errno.EWOULDBLOCK, errno.ECONNREFUSED))
                    break
            else:
                self.fail("could not fill daemon backlog")
            mutation = request("ticket.create", workspace_id="mine", actor_id="worker",
                               mutation_id="wait-before-send", ticket_id="admitted", title="Admitted")
            client = subprocess.Popen(
                [EXE, "call", self.address, mutation["method"], json.dumps(mutation["params"])],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            )
            self.addCleanup(client.wait, 15)
            time.sleep(.18)
        finally:
            os.kill(self.daemon.pid, signal.SIGCONT)
            for connection in sockets:
                connection.close()
        with client:
            stdout, stderr = client.communicate(timeout=15)
            self.assertEqual(client.returncode, 0, (stdout, stderr))
            self.assertTrue(json.loads(stdout)["result"]["meta"]["durable"])

    def test_unrecognized_refusal_and_lost_reply_are_distinct(self):
        address = self.root / "peer"
        with socket.socket(socket.AF_UNIX) as peer:
            peer.bind(str(address))

        cmd = [EXE, "call", address, "ticket.create", json.dumps(dict(
            workspace_id="mine", actor_id="worker", mutation_id="once",
            ticket_id="other-endpoint", title="Exactly once",
        ))]
        result = subprocess.run([*cmd, "--timeout", ".2"], capture_output=True, timeout=10)
        error = json.loads(result.stdout)["error"]["data"]
        self.assertEqual(error["kind"], "Storage_unavailable", result)
        self.assertIn("cannot connect", error["message"])

        address.unlink()
        with socket.socket(socket.AF_UNIX) as peer:
            peer.bind(str(address))
            peer.listen()
            peer.settimeout(10)
            with subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as client:
                connection, _ = peer.accept()
                with connection, connection.makefile("rb") as stream:
                    self.assertEqual(decode(stream)["params"]["mutation_id"], "once")
                stdout, stderr = client.communicate(timeout=10)
                self.assertEqual(client.returncode, 1, (stdout, stderr))
                self.assertEqual(json.loads(stdout)["error"]["data"]["kind"], "Outcome_unknown")
                peer.settimeout(.15)
                with self.assertRaises(TimeoutError):
                    peer.accept()


if __name__ == "__main__":
    unittest.main()
