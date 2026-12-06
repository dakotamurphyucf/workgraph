"""Linux POSIX syscall failure qualification, not a power-loss simulator.
Usage: python3 fault_matrix.py EXECUTABLE SHIM_SO NEW_ABSOLUTE_DIRECTORY
Each case proves interception at the active planning segment, verifies recovery
and retries the exact resource mutation without adding a second frame.
"""
import errno
import itertools
import json
import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import time

exe, shim, root = (Path(value).resolve() for value in sys.argv[1:])
root.mkdir(mode=0o700)


def request(address, method, params):
    body = json.dumps({"jsonrpc": "2.0", "workgraph_api": "0.7", "id": "fault", "method": method, "params": params}).encode()
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(10)
        client.connect(address)
        client.sendall(struct.pack(">I", len(body)) + body)
        def exact(length):
            data = bytearray()
            while len(data) < length:
                part = client.recv(length - len(data))
                if not part:
                    raise EOFError("daemon stopped")
                data.extend(part)
            return data
        return json.loads(exact(struct.unpack(">I", exact(4))[0]))


def check(response):
    if "error" in response:
        raise AssertionError(response)
    return response["result"]


boundaries = ("write", "file_sync")
results = []
for index, (phase, when, action) in enumerate(itertools.product(boundaries, ["before", "after"], ["error", "exit"])):
    case = root / ("%02d-%s-%s-%s" % (index, phase, when, action))
    case.mkdir()
    workspace = case / "workspace"
    segment = workspace / "planning.journal.v1.wgs"
    head = workspace / "HEAD.json"
    arm = case / "arm"
    number = errno.ENOSPC if phase == "write" else errno.EIO
    env = {**os.environ, "LD_PRELOAD": str(shim), "EIO_BACKEND": "posix",
           "WG_FAULT_ARM": str(arm), "WG_FAULT_MATCH": str(segment), "WG_FAULT_EXACT": "1",
           "WG_FAULT_PHASE": phase, "WG_FAULT_WHEN": when, "WG_FAULT_ACTION": action,
           "WG_FAULT_ERRNO": str(number), "WG_FAULT_N": "1"}
    process = None
    with tempfile.TemporaryDirectory(prefix="wg-fault-") as sockets, (case / "daemon.log").open("ab") as log:
        address = str(Path(sockets) / "s")
        def start():
            global process
            process = subprocess.Popen([str(exe), "serve", str(case / "registry"), address], env=env, stdout=log, stderr=log)
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                if process.poll() is not None:
                    raise AssertionError((case / "daemon.log").read_text())
                try:
                    check(request(address, "initialize", {}))
                    return
                except (OSError, EOFError):
                    time.sleep(.01)
            raise AssertionError("startup timeout")
        try:
            start()
            check(request(address, "workspace.create", {"workspace_id": "demo", "name": "Fault fixture", "root": str(workspace), "actor_id": "operator", "mutation_id": "create"}))
            seed = check(request(address, "ticket.create", {
                "workspace_id": "demo", "actor_id": "operator", "mutation_id": "seed",
                "ticket_id": "task", "title": "Previously published",
            }))
            assert seed["meta"]["workspace_revision"] == "1", seed
            base_frame = segment.read_bytes()
            base_head = head.read_bytes()
            assert base_frame
            params = {"workspace_id": "demo", "actor_id": "agent", "mutation_id": "commit",
                      "resource_id": "r", "expected_revision": "0", "title": "Resource", "text": "durable bytes"}
            identity = {key: params[key] for key in ("workspace_id", "actor_id", "mutation_id")}
            arm.touch()
            if action == "exit":
                try:
                    response = request(address, "resource.put_text", params)
                    raise AssertionError("exit boundary did not stop response: " + repr(response))
                except (OSError, EOFError):
                    pass
                process.wait(timeout=10)
                assert process.returncode == 86, process.returncode
            else:
                response = request(address, "resource.put_text", params)
                assert response["error"]["data"]["kind"] == "Outcome_unknown", response
                fenced = request(address, "workspace.receipt", identity)
                assert fenced["error"]["data"]["kind"] == "Outcome_unknown", fenced
            assert Path(str(arm) + ".fired").exists(), "intended boundary was not intercepted"
            arm.unlink()
            if process.poll() is None:
                process.kill()
                process.wait(timeout=10)
            start()
            prior = check(request(address, "workspace.receipt", identity))
            should_commit = phase == "file_sync" or when == "after"
            assert prior["data"]["status"] == ("committed" if should_commit else "absent"), prior
            recovered = segment.read_bytes()
            assert recovered.startswith(base_frame), recovered
            assert (len(recovered) > len(base_frame)) == should_commit
            result = check(request(address, "resource.put_text", params))
            assert result["meta"] == {"workspace_revision": "2", "durable": True}, result
            installed = segment.read_bytes()
            if should_commit:
                assert result == prior["data"]["response"]
                assert installed == recovered
            assert result == check(request(address, "resource.put_text", params))
            assert segment.read_bytes() == installed and head.read_bytes() == base_head
            assert check(request(address, "resource.read", {
                "workspace_id": "demo", "resource_id": "r",
            }))["data"]["text"] == params["text"]
            check(request(address, "daemon.shutdown", {}))
            process.wait(timeout=10)
            assert process.returncode == 0, process.returncode
            item = {"boundary": phase, "when": when, "action": action, "errno": number, "recovered_before_retry": prior["data"]["status"], "result": "passed"}
            results.append(item)
            print(json.dumps(item), flush=True)
        finally:
            if process is not None and process.poll() is None:
                process.kill()
                process.wait(timeout=10)
(root / "results.json").write_text(json.dumps(results, indent=2) + "\n")
print(json.dumps({"passed": len(results), "backend": "posix", "power_loss_simulated": False}), flush=True)
