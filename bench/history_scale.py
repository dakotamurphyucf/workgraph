"""Compare socket history reads against two daemons using a single retained journal.

Use a fresh directory. The baseline creates the corpus. Every timed series
opens it anew and runs the same queries. For a format-6 baseline and newer
candidate, convert a separate copy before timing with --migrate-candidate.
Derived indexes and the OS page cache may already be warm. Every full public
response must match the baseline.
"""
import argparse
import base64
import hashlib
import json
from pathlib import Path
import statistics
import subprocess
import tempfile
import time

from durable_capacity import Fixture, WORKSPACE


def seed(fixture, batches):
    fixture.admin("workspace.create", workspace_id=WORKSPACE, root=str(fixture.workspace),
                  name="History comparison")
    fixture.ok("session.create", fixture.mutation("create", session_id="events", title="Transcript"))
    heads = []
    for batch in range(batches):
        events = []
        for number in range(batch * 50 + 1, (batch + 1) * 50 + 1):
            payload = f"Message {number:06d} ".encode() + b"x" * 2048
            content = {"kind": "inline", "bytes_base64": base64.b64encode(payload).decode()}
            events.append(dict(client_id=f"event-{number}", role="user", kind="message",
                               phase="completed", payload=content, searchable_text=content))
        fixture.ok("session.append", fixture.mutation(f"append-{batch}", session_id="events",
                                                       events=events))
        session = fixture.ok("session.get", dict(workspace_id=WORKSPACE, session_id="events"))
        heads.append(session["meta"]["history_capture"]["head"])
    return heads


def queries(heads):
    def event(number):
        return dict(session_id="events", sequence=str(number))

    # Older pin is nine batches back and includes the complete selected page.
    start = (len(heads) - 11) * 50
    page = dict(session_id="events", direction="after", anchor=str(start), limit="100",
                max_bytes="1048576")
    refs = [event(i) for i in range(start, start + 60)]
    return [
        ("recent pin", "history.read", dict(page, head=heads[-2])),
        ("older pin", "history.read", dict(page, head=heads[-10])),
        ("page", "history.read", page),
        ("small page", "history.read", dict(page, max_bytes="4096")),
        ("backward", "history.read", dict(page, direction="before")),
        ("around", "history.read", dict(page, direction="around")),
        ("get", "history.get", dict(event_ref=event(start))),
        ("payload", "history.payload", dict(event_ref=event(start), max_bytes="4096")),
        ("60 payloads", "history.payloads", dict(event_refs=refs, max_bytes="1048576")),
        ("limited payloads", "history.payloads", dict(event_refs=refs, max_bytes="16384")),
        ("selective", "history.search", dict(text=f"Message {len(heads) * 50 - 10:06d}")),
        ("absent", "history.search", dict(text="missing-text")),
        ("dense", "history.search", dict(text="Message", limit="100")),
    ]


def run(args):
    root = args.directory.resolve()
    root.mkdir(mode=0o700, parents=True, exist_ok=False)
    with tempfile.TemporaryDirectory(prefix="wg-history-", dir="/tmp") as sockets:
        baseline = Fixture(None, root, Path(sockets) / "s", "history")
        candidate = baseline
        try:
            baseline.start(args.baseline.resolve())
            heads = seed(baseline, args.batches)
            baseline.stop()
            if args.migrate_candidate:
                destination = root / "candidate"
                destination.mkdir(mode=0o700)
                candidate = Fixture(None, destination, Path(sockets) / "c", "history-candidate")
                report = subprocess.run(
                    [str(args.candidate.resolve()), "migrate", "--from", "workspace-6",
                     "--source", str(baseline.workspace), "--destination", str(candidate.workspace)],
                    check=True, capture_output=True, text=True, timeout=180,
                )
                assert json.loads(report.stdout)["history_head"] == heads[-1]
                candidate.start(args.candidate.resolve())
                candidate.admin("workspace.register", root=str(candidate.workspace))
                candidate.stop()
            expected = {}
            for label, binary in [("baseline", args.baseline), ("candidate", args.candidate),
                                  ("candidate", args.candidate), ("baseline", args.baseline)]:
                fixture = baseline if label == "baseline" else candidate
                start = time.monotonic()
                fixture.start(binary.resolve())
                print(json.dumps(dict(binary=label, stage="reopen", seconds=time.monotonic() - start)),
                      flush=True)
                for name, method, params in queries(heads):
                    elapsed = []
                    for _ in range(args.samples):
                        start = time.monotonic()
                        result = fixture.ok(method, dict(workspace_id=WORKSPACE, **params))
                        elapsed.append((time.monotonic() - start) * 1000)
                        wire = json.dumps(result, sort_keys=True, separators=(",", ":")).encode()
                        digest = hashlib.sha256(wire).hexdigest()
                        if expected.setdefault(name, digest) != digest:
                            raise ValueError(f"{label} returned a different envelope for {name}")
                    print(json.dumps(dict(binary=label, query=name, first_ms=elapsed[0],
                                          warm_median_ms=statistics.median(elapsed[1:]),
                                          digest=digest)), flush=True)
                fixture.stop()
        finally:
            baseline.stop()
            baseline.log.close()
            if candidate is not baseline:
                candidate.stop()
                candidate.log.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("baseline", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--batches", default=32, type=int, help="50 events per batch")
    parser.add_argument("--samples", default=5, type=int, help="first plus warm calls per series")
    parser.add_argument("--migrate-candidate", action="store_true",
                        help="convert a format-6 baseline to current storage in a separate candidate root")
    args = parser.parse_args()
    if args.batches < 13 or args.samples < 2:
        parser.error("use at least 13 batches and two samples")
    run(args)
