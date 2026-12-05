"""Linux POSIX recovery qualification for visible but unconfirmed publications.

Run from the checkout with the same shim as fault_matrix.py:
  ./dev build bench/recovery_fault_probe.exe
  python3 bench/recovery_faults.py PROBE_EXE SHIM_SO NEW_DIRECTORY

The shim interrupts syscalls while retaining the Linux kernel's live filesystem
view. It does not simulate power loss or a storage device losing dirty data.
"""

import errno
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
from typing import NamedTuple


class Fault(NamedTuple):
    phase: str
    path: Path
    when: str = "before"
    action: str = "error"


class Probe:
    def __init__(self, executable, shim):
        self.executable = executable
        self.shim = shim

    def run(self, operation, workspace, fault=None, *, expect_fault=True):
        env = {**os.environ, "EIO_BACKEND": "posix"}
        arm = workspace.with_suffix(".arm")
        marker = arm.with_suffix(".arm.fired")
        assert not arm.exists() and not marker.exists()
        if fault:
            env.update(
                LD_PRELOAD=str(self.shim),
                WG_FAULT_ARM=str(arm),
                WG_FAULT_MATCH=str(fault.path),
                WG_FAULT_PHASE=fault.phase,
                WG_FAULT_WHEN=fault.when,
                WG_FAULT_ACTION=fault.action,
                WG_FAULT_ERRNO=str(errno.EIO),
                WG_FAULT_EXACT="1",
            )
            # Mutations arm after open so a fault aimed at publication cannot
            # instead be consumed while stabilizing the already committed head.
            if operation in ("open", "h_open", "h_open_child"):
                arm.touch()
        result = subprocess.run(
            [str(self.executable), operation, str(workspace)],
            text=True, capture_output=True, env=env, timeout=15,
        )
        fired = marker.is_file()
        arm.unlink(missing_ok=True)
        marker.unlink(missing_ok=True)
        assert fired == (fault is not None and expect_fault), (operation, fault, result)
        expected_exit = 86 if fault and fault.action == "exit" else 0
        assert result.returncode == expected_exit, (operation, fault, result)
        return result.stdout.strip()

    def ok(self, operation, workspace, fault=None):
        response = self.run(operation, workspace, fault, expect_fault=False)
        assert response.startswith("ok "), (operation, response)
        return json.loads(response[3:])

    def fails(self, operation, workspace, fault=None, *, error="Storage_unavailable"):
        response = self.run(operation, workspace, fault)
        assert response == f"error {error}", (operation, response)


def digest(content):
    return hashlib.sha256(content).hexdigest()


def files(workspace, relative):
    return sorted(path for path in (workspace / relative).iterdir() if ".tmp-" not in path.name)


def passed(case, receipt=None):
    print(json.dumps({"case": case, "result": "passed", "receipt": receipt}), flush=True)


def planning_cases(probe, root):
    payload = b"interrupted resource publication"
    reference = root / "planning-reference"
    assert probe.ok("create", reference) == {}
    receipt = probe.ok("commit", reference)
    assert receipt["durable"] and receipt["workspace_revision"] == "1"
    [reference_tx] = files(reference, "transactions")

    for case, retry in (
        ("blob", "commit"), ("blob-reference", "publish"),
        ("transaction", "commit"), ("head", "commit"),
    ):
        workspace = root / f"planning-{case}"
        assert probe.ok("create", workspace) == {}
        head = workspace / "HEAD.json"
        previous = head.read_bytes()
        if case == "head":
            assert probe.run("commit", workspace, Fault("rename", head, "after", "exit")) == ""
            published = head.read_bytes()
            assert published != previous
            probe.fails("open", workspace, Fault("directory_sync", workspace))
            assert head.read_bytes() == published
        else:
            if case in ("blob", "blob-reference"):
                target = workspace / "blobs" / digest(payload)
                expected = payload
            else:
                target = workspace / "transactions" / reference_tx.name
                expected = reference_tx.read_bytes()
            probe.fails("commit", workspace, Fault("rename", target, "after"))
            assert target.read_bytes() == expected and head.read_bytes() == previous
            assert probe.ok("open", workspace) is None
            target.chmod(0o400)
            for fault in (Fault("file_sync", target), Fault("directory_sync", target.parent)):
                probe.fails(retry, workspace, fault)
                assert head.read_bytes() == previous and target.read_bytes() == expected
                assert probe.ok("open", workspace) is None
            assert probe.ok(retry, workspace) == receipt
        assert probe.ok("open", workspace) == receipt
        [transaction] = files(workspace, "transactions")
        [blob] = files(workspace, "blobs")
        assert transaction.read_bytes() == reference_tx.read_bytes()
        assert blob.read_bytes() == payload
        assert head.read_bytes() == (reference / "HEAD.json").read_bytes()
        passed(f"planning:{case}", receipt)

    for case, relative, name in (
        ("blob", "blobs", digest(payload)),
        ("transaction", "transactions", reference_tx.name),
    ):
        workspace = root / f"planning-invalid-{case}"
        assert probe.ok("create", workspace) == {}
        head = workspace / "HEAD.json"
        previous = head.read_bytes()
        target = workspace / relative / name
        target.write_bytes(b"corrupt interrupted publication")
        probe.fails("commit", workspace, error="Corrupt_store")
        assert head.read_bytes() == previous and probe.ok("open", workspace) is None
        passed(f"planning:invalid-{case}")


def setup_history(probe, workspace):
    assert probe.ok("create", workspace) == {}
    assert probe.ok("h_create", workspace)["durable"]
    assert probe.ok("h_open", workspace) is None
    head = workspace / "history" / "HEAD.json"
    return head, head.read_bytes()


def check_history_receipt(probe, operation, workspace):
    receipt = probe.ok("h_open", workspace)
    assert receipt["durable"] and receipt["through"] == "1" and len(receipt["events"]) == 1
    assert probe.ok(operation, workspace) == receipt
    assert len(files(workspace, "history/batches")) == 2
    return receipt


def history_cases(probe, root):
    payload = b"inherited history needle payload"
    for case, operation in (
        ("inline", "h_inline"),
        ("payload-ref", "h_ref"),
        ("searchable-ref", "h_search"),
        ("attachment-ref", "h_attachment"),
    ):
        workspace = root / f"history-{case}"
        head, previous = setup_history(probe, workspace)
        target = workspace / "blobs" / digest(payload)
        file_fault = Fault("file_sync", target)
        probe.fails("h_inline", workspace, file_fault)
        assert target.read_bytes() == payload and head.read_bytes() == previous
        target.chmod(0o400)
        probe.fails(operation, workspace, file_fault)
        assert head.read_bytes() == previous and probe.ok("h_open", workspace) is None
        if case == "inline":
            # The first blob-directory sync here belongs to the orphan payload.
            probe.fails(operation, workspace, Fault("directory_sync", target.parent))
            assert head.read_bytes() == previous and probe.ok("h_open", workspace) is None
        receipt = probe.ok(operation, workspace)
        assert check_history_receipt(probe, operation, workspace) == receipt
        assert target.read_bytes() == payload
        passed(f"history:{case}", receipt)

    workspace = root / "history-batch"
    head, previous = setup_history(probe, workspace)
    [old_batch] = files(workspace, "history/batches")
    directory_fault = Fault("directory_sync", old_batch.parent)
    probe.fails("h_inline", workspace, directory_fault)
    [pending_batch] = set(files(workspace, "history/batches")) - {old_batch}
    pending = pending_batch.read_bytes()
    for fault in (Fault("file_sync", pending_batch), directory_fault):
        probe.fails("h_inline", workspace, fault)
        assert head.read_bytes() == previous and probe.ok("h_open", workspace) is None
        assert pending_batch.read_bytes() == pending
    pending_batch.write_bytes(b"corrupt interrupted batch")
    probe.fails("h_inline", workspace, error="Corrupt_store")
    assert head.read_bytes() == previous and probe.ok("h_open", workspace) is None
    pending_batch.write_bytes(pending)
    receipt = probe.ok("h_inline", workspace)
    assert check_history_receipt(probe, "h_inline", workspace) == receipt
    assert pending_batch.read_bytes() == pending
    passed("history:batch", receipt)

    workspace = root / "history-head"
    head, previous = setup_history(probe, workspace)
    assert probe.run("h_inline", workspace, Fault("rename", head, "after", "exit")) == ""
    published = head.read_bytes()
    assert published != previous
    probe.fails("h_open", workspace, Fault("directory_sync", head.parent))
    assert head.read_bytes() == published
    passed("history:head", check_history_receipt(probe, "h_inline", workspace))

    workspace = root / "history-directory"
    assert probe.ok("create", workspace) == {}
    directory_fault = Fault("directory_sync", workspace)
    probe.fails("h_create", workspace, directory_fault)
    assert (workspace / "history").is_dir() and not (workspace / "history/HEAD.json").exists()
    probe.fails("h_open", workspace, directory_fault)
    assert probe.ok("h_create", workspace)["durable"]
    receipt = probe.ok("h_inline", workspace)
    assert check_history_receipt(probe, "h_inline", workspace) == receipt
    passed("history:directory", receipt)

    workspace = root / "history-committed-reference"
    setup_history(probe, workspace)
    assert probe.ok("h_inline", workspace)["durable"]
    assert probe.ok("h_fork", workspace)["durable"]
    target = workspace / "blobs" / digest(payload)
    # The same committed digest backs the inherited payload, searchable text
    # and an attachment. A committed immutable blob needs no per-use sync.
    receipt = probe.ok("h_inherit", workspace, Fault("file_sync", target))
    assert receipt["through"] == "1" and receipt["durable"]
    assert probe.ok("h_open_child", workspace) == receipt
    assert target.read_bytes() == payload and len(files(workspace, "history/batches")) == 4
    passed("history:committed-reference", receipt)


def main():
    executable, shim, root = (Path(value).resolve() for value in sys.argv[1:])
    root.mkdir(mode=0o700)
    probe = Probe(executable, shim)
    planning_cases(probe, root)
    history_cases(probe, root)


if __name__ == "__main__":
    main()
