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
    filename = "planning.journal.v1.wgs"
    reference = root / "planning-reference"
    assert probe.ok("create", reference) == {}
    assert probe.ok("seed", reference)["workspace_revision"] == "1"
    receipt = probe.ok("commit", reference)
    assert receipt["durable"] and receipt["workspace_revision"] == "2"
    complete_reference = (reference / filename).read_bytes()
    base_head = (reference / "HEAD.json").read_bytes()
    assert probe.ok("open", reference) == receipt
    assert not files(reference, "transactions") and not files(reference, "blobs")

    for corruption in ("torn", "complete-corrupt"):
        workspace = root / f"planning-{corruption}"
        assert probe.ok("create", workspace) == {}
        assert probe.ok("seed", workspace)["workspace_revision"] == "1"
        segment = workspace / filename
        prefix = segment.read_bytes()
        probe.fails("commit", workspace, Fault("file_sync", segment), error="Outcome_unknown")
        complete = segment.read_bytes()
        assert complete == complete_reference and complete.startswith(prefix)
        if corruption == "torn":
            segment.write_bytes(complete[:len(prefix) + 60])
            assert probe.ok("open", workspace) is None
            assert segment.read_bytes() == prefix
        else:
            damaged = bytearray(complete)
            damaged[-9] ^= 1
            segment.write_bytes(damaged)
            probe.fails("open", workspace, error="Corrupt_store")
            assert segment.read_bytes() == damaged
            segment.write_bytes(complete)
            assert probe.ok("open", workspace) == receipt
        assert probe.ok("commit", workspace) == receipt
        assert probe.ok("open", workspace) == receipt
        assert segment.read_bytes() == complete_reference
        assert (workspace / "HEAD.json").read_bytes() == base_head
        passed(f"planning:{corruption}", receipt)

    workspace = root / "planning-activation"
    assert probe.ok("create", workspace) == {}
    marker = workspace / "planning.journal.v1.json"
    assert probe.run("commit", workspace, Fault("rename", marker, "after", "exit")) == ""
    assert marker.is_file() and (workspace / filename).stat().st_size == 0
    assert probe.ok("open", workspace) is None
    activated = probe.ok("commit", workspace)
    assert activated["durable"] and activated["workspace_revision"] == "1"
    assert probe.ok("open", workspace) == activated
    passed("planning:activation", activated)

    workspace = root / "planning-loose-adoption"
    assert probe.ok("create", workspace) == {}
    target = workspace / "blobs" / digest(payload)
    target.write_bytes(payload)
    target.chmod(0o400)
    for fault in (Fault("file_sync", target), Fault("directory_sync", target.parent)):
        probe.fails("publish", workspace, fault)
        assert target.read_bytes() == payload and probe.ok("open", workspace) is None
        assert not (workspace / filename).exists()
    adopted = probe.ok("publish", workspace)
    assert adopted["durable"] and adopted["workspace_revision"] == "1"
    assert probe.ok("open", workspace) == adopted
    passed("planning:loose-adoption", adopted)

    workspace = root / "planning-invalid-loose-blob"
    assert probe.ok("create", workspace) == {}
    target = workspace / "blobs" / digest(payload)
    target.write_bytes(b"corrupt interrupted publication")
    probe.fails("publish", workspace, error="Corrupt_store")
    assert not (workspace / filename).exists() and probe.ok("open", workspace) is None
    passed("planning:invalid-loose-blob")


def setup_history(probe, workspace):
    assert probe.ok("create", workspace) == {}
    assert probe.ok("h_create", workspace)["durable"]
    assert probe.ok("h_open", workspace) is None
    segment = workspace / "history/journal.v1.wgs"
    return segment, segment.read_bytes()


def check_history_receipt(probe, operation, workspace):
    segment = workspace / "history/journal.v1.wgs"
    published = segment.read_bytes()
    receipt = probe.ok("h_open", workspace)
    assert receipt["durable"] and receipt["through"] == "1" and len(receipt["events"]) == 1
    assert probe.ok(operation, workspace) == receipt
    assert segment.read_bytes() == published
    return receipt


def history_cases(probe, root):
    payload = b"inherited history needle payload"
    workspace = root / "history-inline"
    segment, previous = setup_history(probe, workspace)
    probe.fails("h_inline", workspace, Fault("write", segment))
    assert segment.read_bytes() == previous and probe.ok("h_open", workspace) is None
    receipt = probe.ok("h_inline", workspace)
    assert check_history_receipt(probe, "h_inline", workspace) == receipt
    assert segment.read_bytes().startswith(previous)
    passed("history:inline", receipt)

    for case, operation in (
        ("payload-ref", "h_ref"), ("searchable-ref", "h_search"),
        ("attachment-ref", "h_attachment"),
    ):
        workspace = root / f"history-{case}"
        segment, previous = setup_history(probe, workspace)
        target = workspace / "blobs" / digest(payload)
        # A complete-looking orphan can be left by an interrupted resource write.
        target.write_bytes(payload)
        target.chmod(0o400)
        for fault in (Fault("file_sync", target), Fault("directory_sync", target.parent)):
            probe.fails(operation, workspace, fault)
            assert segment.read_bytes() == previous and probe.ok("h_open", workspace) is None
        receipt = probe.ok(operation, workspace)
        assert check_history_receipt(probe, operation, workspace) == receipt
        assert target.read_bytes() == payload
        passed(f"history:{case}", receipt)

    workspace = root / "history-torn-frame"
    segment, previous = setup_history(probe, workspace)
    probe.fails("h_inline", workspace, Fault("file_sync", segment))
    candidate = segment.read_bytes()
    assert candidate.startswith(previous) and len(candidate) > len(previous) + 60
    segment.write_bytes(candidate[:len(previous) + 60])
    assert probe.ok("h_open", workspace) is None
    assert segment.read_bytes() == previous
    receipt = probe.ok("h_inline", workspace)
    assert check_history_receipt(probe, "h_inline", workspace) == receipt
    assert segment.read_bytes() == candidate
    passed("history:torn-frame", receipt)

    workspace = root / "history-sync"
    segment, previous = setup_history(probe, workspace)
    assert probe.run("h_inline", workspace, Fault("file_sync", segment, "after", "exit")) == ""
    published = segment.read_bytes()
    assert published.startswith(previous) and published != previous
    probe.fails("h_open", workspace, Fault("file_sync", segment))
    assert segment.read_bytes() == published
    # A complete frame with damaged bytes must not be treated as a torn suffix.
    damaged = bytearray(published)
    damaged[-9] ^= 1
    segment.write_bytes(damaged)
    probe.fails("h_open", workspace, error="Corrupt_store")
    assert segment.read_bytes() == damaged
    segment.write_bytes(published)
    passed("history:sync", check_history_receipt(probe, "h_inline", workspace))

    workspace = root / "history-directory"
    assert probe.ok("create", workspace) == {}
    directory_fault = Fault("directory_sync", workspace)
    probe.fails("h_create", workspace, directory_fault)
    assert (workspace / "history").is_dir()
    assert not (workspace / "history/journal.v1.json").exists()
    probe.fails("h_open", workspace, directory_fault)
    assert probe.ok("h_create", workspace)["durable"]
    receipt = probe.ok("h_inline", workspace)
    assert check_history_receipt(probe, "h_inline", workspace) == receipt
    passed("history:directory", receipt)

    workspace = root / "history-committed-reference"
    segment, _ = setup_history(probe, workspace)
    assert probe.ok("h_inline", workspace)["durable"]
    assert probe.ok("h_fork", workspace)["durable"]
    target = workspace / "blobs" / digest(payload)
    # One committed segment extent backs payload, searchable text and attachment.
    # Its logical digest remains available without a loose per-use sync.
    receipt = probe.ok("h_inherit", workspace, Fault("file_sync", target))
    assert receipt["through"] == "1" and receipt["durable"]
    published = segment.read_bytes()
    assert probe.ok("h_open_child", workspace) == receipt
    assert probe.ok("h_inherit", workspace) == receipt
    assert segment.read_bytes() == published
    passed("history:committed-reference", receipt)

    # Native-only content can be adopted by a planning resource. A failure
    # publishing the materialized copy must leave the planning HEAD untouched.
    assert not target.exists()
    old_planning_head = (workspace / "HEAD.json").read_bytes()
    probe.fails("publish-history-blob", workspace, Fault("directory_sync", target.parent))
    assert (workspace / "HEAD.json").read_bytes() == old_planning_head
    assert probe.ok("open", workspace) is None
    adoption = probe.ok("publish-history-blob", workspace)
    assert adoption["durable"] and target.read_bytes() == payload
    assert segment.read_bytes() == published and probe.ok("open", workspace) == adoption
    passed("planning:adopt-native-history-blob", adoption)


def rotation_cases(probe, root):
    cases = (
        ("prepare", "file_sync", "journal.v1.000001.wgs", "after", False),
        ("authorize", "rename", "journal.v1.json", "after", False),
        ("append", "write", "journal.v1.000001.wgs", "after", True),
    )
    for name, phase, filename, when, complete_frame in cases:
        workspace = root / f"history-rotation-{name}"
        sealed, old = setup_history(probe, workspace)
        successor = sealed.parent / "journal.v1.000001.wgs"
        if complete_frame:
            # Start from an empty prepared successor so the intercepted
            # write is the frame, even on a backend that issues empty writes.
            successor.touch()
        fault = Fault(phase, sealed.parent / filename, when, "exit")
        assert probe.run("h_rotate", workspace, fault) == ""
        prior = probe.ok("h_open", workspace)
        assert (prior is not None) == complete_frame
        receipt = probe.ok("h_rotate", workspace)
        assert receipt["durable"] and receipt["through"] == "1"
        if complete_frame:
            assert receipt == prior
        size = successor.stat().st_size
        assert size > 0 and sealed.read_bytes() == old
        assert probe.ok("h_rotate", workspace) == receipt
        assert successor.stat().st_size == size
        passed(f"history:rotation-{name}", receipt)


def main():
    executable, shim, root = (Path(value).resolve() for value in sys.argv[1:])
    root.mkdir(mode=0o700)
    probe = Probe(executable, shim)
    planning_cases(probe, root)
    history_cases(probe, root)
    rotation_cases(probe, root)


if __name__ == "__main__":
    main()
