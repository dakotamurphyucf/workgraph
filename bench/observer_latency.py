"""Measure acknowledgement-to-feed and ticket-read latency during two write bursts.

Run: python3 bench/observer_latency.py trial NEW_DIRECTORY WORKGRAPH [--group] [--search]
Each trial uses two disposable workspaces and retains timing logs and summary.json.
"""

import argparse
import asyncio
import json
import os
from bisect import bisect_right
from collections import defaultdict
import math
from pathlib import Path
import sys
import tempfile
from time import monotonic as now
from types import SimpleNamespace

import production_scale as scale


def emit(out, kind, **data):
    out.write(json.dumps(dict(kind=kind, **data), separators=(",", ":")) + "\n")


async def observer(args):
    directory = Path(args.directory)
    stopped = directory / "stop"
    with (
        open(os.devnull, "w") as sink,
        (directory / "reads.jsonl").open("x", buffering=1) as out,
    ):
        rpc = scale.RpcClient(
            args.socket, 120, 20, SimpleNamespace(requests=sink), "observer"
        )
        ticket = dict(workspace_id="work", ticket_id="t-0000", limit="2")

        async def feed():
            last = int(args.revision)
            position = dict(after=str(last))
            while not stopped.exists() or last < int(stopped.read_text()):
                result = await rpc.call(
                    "changes.wait",
                    dict(
                        workspace_id="work", timeout_ms="25000", limit="100", **position
                    ),
                )
                seen = now()
                data = result["data"]
                revisions = [int(item["revision"]) for item in data["items"]]
                if revisions:
                    assert revisions == list(range(last + 1, last + 1 + len(revisions)))
                    last = revisions[-1]
                    refreshed = await rpc.call("ticket.context", ticket)
                    done = now()
                    assert (
                        refreshed["data"]["ticket"]["ticket_id"] == ticket["ticket_id"]
                    )
                    assert int(refreshed["meta"]["workspace_revision"]) >= last
                    emit(
                        out, "feed", lo=revisions[0], hi=last, seen=seen, displayed=done
                    )
                assert not data["needs_larger_budget"]
                position = dict(cursor=data["cursor"])

        async def probe(due):
            start = now()
            result = await rpc.call("ticket.context", ticket)
            assert result["data"]["ticket"]["ticket_id"] == ticket["ticket_id"]
            emit(out, "probe", due=due, start=start, end=now())

        async def probes():
            due = now()
            pending = set()
            while not stopped.exists():
                await asyncio.sleep(max(0, due - now()))
                for task in list(pending):
                    if task.done():
                        pending.remove(task)
                        task.result()
                if len(pending) < 16:
                    pending.add(asyncio.create_task(probe(due)))
                else:
                    emit(out, "missed", due=due)
                due += 0.2
            await asyncio.gather(*pending)

        async def search():
            while not stopped.exists() and args.search:
                start = now()
                result = await rpc.call(
                    "search.query",
                    dict(workspace_id="other", text="synthetic ticket", limit="20"),
                )
                assert len(result["data"]["items"]) == 20
                emit(out, "search", start=start, end=now())
                await asyncio.sleep(0.25)

        (directory / "ready").touch()
        await asyncio.gather(feed(), probes(), search())


async def trial(args):
    directory = Path(args.directory).resolve()
    directory.mkdir()
    with (
        tempfile.TemporaryDirectory(dir="/tmp", prefix="wg-obs-") as temp,
        (directory / "daemon.log").open("w") as log,
        open(os.devnull, "w") as sink,
        (directory / "writes.jsonl").open("x", buffering=1) as out,
    ):
        root = Path(temp)
        socket = str(root / "service.sock")
        rpc = scale.RpcClient(socket, 120, 20, SimpleNamespace(requests=sink), "work")
        daemon = scale.Daemon(
            SimpleNamespace(executable=args.binary, rpc_timeout=120),
            rpc,
            root,
            log,
            group_planning_writes=args.group,
        )
        child = None
        last_measured_revision = 0

        async def write(method, actor, key, **params):
            nonlocal last_measured_revision
            start = now()
            result = await rpc.mutate(method, "work", key, actor=actor, **params)
            assert result["meta"]["durable"]
            last_measured_revision = max(
                last_measured_revision, int(result["meta"]["workspace_revision"])
            )
            emit(
                out,
                "write",
                method=method,
                rev=int(result["meta"]["workspace_revision"]),
                start=start,
                ack=now(),
            )
            return result["data"]

        async def claim(i):
            actor, run = f"agent-{i}", f"run-{i}"
            await write(
                "run.register",
                actor,
                "register",
                target_run_id=run,
                objective="Observer load qualification",
            )
            claim = await write(
                "ticket.claim_next",
                actor,
                "claim",
                run_id=run,
                target_run_id=run,
                attempt_id=f"attempt-{i}",
            )
            assert claim["kind"] == "selected"
            return (
                actor,
                dict(
                    run_id=run,
                    ticket_id=claim["claim"]["ticket_id"],
                    token=claim["claim"]["token"],
                ),
            )

        async def paced(i, worker):
            actor, scope = worker
            for turn in range(2):
                spread = 0.5 + ((i * 37 + turn * 73) % 101) / 100
                await asyncio.sleep(args.think * spread)
                start = now()
                val = await rpc.call(
                    "ticket.context",
                    dict(workspace_id="work", ticket_id=scope["ticket_id"], limit="5"),
                )
                assert val["data"]["ticket"]["ticket_id"] == scope["ticket_id"]
                emit(out, "agent_read", start=start, end=now())
                await write(
                    "ticket.progress",
                    actor,
                    f"progress-{turn}",
                    body="Completed work interval",
                    **scope,
                )

        def phase(name):
            emit(out, "phase", name=name, at=now())
            print(directory.name, name, flush=True)

        async def markers(name, seconds):
            until = now() + seconds
            i = 0
            while now() < until:
                await write(
                    "comment.add",
                    "marker",
                    f"{name}-{i}",
                    target=dict(kind="ticket", id="t-0000"),
                    body="Monitoring checkpoint",
                )
                i += 1
                await asyncio.sleep(0.25)

        try:
            await daemon.start()
            for workspace, count in [("work", args.clients), ("other", args.other)]:
                await scale.seed(
                    rpc,
                    daemon,
                    workspace,
                    [scale.seed_ticket(i) for i in range(count)]
                    + list(scale.seed_comments(count, 2)),
                    search=args.search and workspace == "other",
                )
            head = int(
                (await rpc.call("workspace.get", dict(workspace_id="work")))["meta"][
                    "workspace_revision"
                ]
            )
            child = await asyncio.create_subprocess_exec(
                sys.executable,
                __file__,
                "child",
                str(directory),
                socket,
                str(head),
                *(["--search"] if args.search else []),
            )
            while not (directory / "ready").exists():
                if child.returncode is not None:
                    raise RuntimeError("observer startup failed")
                await asyncio.sleep(0.02)
            phase("baseline")
            await markers("baseline", 3)
            phase("launch")
            workers = await asyncio.gather(*(claim(i) for i in range(args.clients)))
            assert len({scope["ticket_id"] for _, scope in workers}) == args.clients
            phase("paced")
            await asyncio.gather(*(paced(i, w) for i, w in enumerate(workers)))
            phase("finish_burst")
            await asyncio.gather(
                *(
                    write(
                        "ticket.finish",
                        actor,
                        "finish",
                        evidence="Observer qualification done",
                        **scope,
                    )
                    for actor, scope in workers
                )
            )
            phase("recovery")
            await markers("recovery", 5)
            phase("end")
            (directory / "finish-revision").write_text(str(last_measured_revision))
            (directory / "finish-revision").rename(directory / "stop")
            await write(
                "comment.add",
                "marker",
                "wake",
                target=dict(kind="ticket", id="t-0000"),
                body="Stop observer",
            )
            await asyncio.wait_for(child.wait(), 35)
            assert child.returncode == 0
            assert all(s.status == "ok" for s in rpc.samples)
            summary = analyze(directory)
            (directory / "summary.json").write_text(
                json.dumps(summary, indent=2) + "\n"
            )
            print("passed", directory.name, flush=True)
        finally:
            if child and child.returncode is None:
                child.terminate()
                await child.wait()
            await daemon.stop()


def records(path):
    return [json.loads(line) for line in path.read_text().splitlines()]


def distribution(values):
    stats = scale.distribution(values)
    return {key: round(value, 2) for key, value in stats.items()}


def analyze(path):
    writer, reader = records(path / "writes.jsonl"), records(path / "reads.jsonl")
    phases = {r["name"]: r["at"] for r in writer if r["kind"] == "phase"}
    assert list(phases) == [
        "baseline",
        "launch",
        "paced",
        "finish_burst",
        "recovery",
        "end",
    ]
    order, times = list(phases), list(phases.values())

    def phase(t):
        i = bisect_right(times, t) - 1
        return order[i] if i >= 0 else "setup"

    metrics = defaultdict(lambda: defaultdict(list))
    received = {}
    for r in reader:
        if r["kind"] == "feed":
            assert {k for k in range(r["lo"], r["hi"] + 1)}.isdisjoint(received)
            for rev in range(r["lo"], r["hi"] + 1):
                received[rev] = r
        if r["kind"] == "probe":
            g = metrics[phase(r["due"])]
            g["probe"].append((r["end"] - r["due"]) * 1000)
            g["scheduler"].append((r["start"] - r["due"]) * 1000)
        if r["kind"] == "search":
            metrics[phase(r["start"])]["search"].append((r["end"] - r["start"]) * 1000)
        if r["kind"] == "missed":
            metrics[phase(r["due"])]["missed"].append(1)
    writes = [r for r in writer if r["kind"] == "write" and r["start"] < phases["end"]]
    revisions = sorted(r["rev"] for r in writes)
    assert revisions == list(range(revisions[0], revisions[-1] + 1))
    for r in writes:
        v = received[r["rev"]]
        g = metrics[phase(r["start"])]
        # The reader and writer use the same monotonic clock. A reader may
        # receive a committed change before the writer receives its acknowledgement.
        g["ack_seen"].append(max(0, (v["seen"] - r["ack"]) * 1000))
        g["ack_visible"].append(max(0, (v["displayed"] - r["ack"]) * 1000))
        g["offer_visible"].append((v["displayed"] - r["start"]) * 1000)
        g["ack"].append((r["ack"] - r["start"]) * 1000)
    for r in writer:
        if r["kind"] == "agent_read":
            metrics[phase(r["start"])]["agent_read"].append(
                (r["end"] - r["start"]) * 1000
            )
    m = {
        p: {k: distribution(v) for k, v in sorted(g.items())}
        for p, g in metrics.items()
    }
    for i, p in enumerate(order[:-1]):
        m[p]["seconds"] = round(times[i + 1] - times[i], 3)
        m[p]["missed_count"] = len(metrics[p].get("missed", []))
    # Time after last finish acknowledgement until the observer has caught up
    # on every finish, using its validated display read.
    finish = [r for r in writes if r["method"] == "ticket.finish"]
    m["finish_drained_ms"] = round(
        max(
            0,
            max(received[r["rev"]]["displayed"] for r in finish)
            - max(r["ack"] for r in finish),
        )
        * 1000,
        2,
    )
    m["verified_writes"] = len(writes)
    m["feed_pages"] = sum(r["kind"] == "feed" for r in reader)
    return m


def main():
    parser = argparse.ArgumentParser()
    commands = parser.add_subparsers(dest="role", required=True)
    p = commands.add_parser("trial")
    p.add_argument("directory")
    p.add_argument("binary", type=lambda value: Path(value).resolve(strict=True))
    p.add_argument("--clients", type=int, default=1000)
    p.add_argument("--other", type=int, default=1800)
    p.add_argument("--think", type=float, default=12)
    p.add_argument("--group", action="store_true")
    p.add_argument("--search", action="store_true")
    p = commands.add_parser("child")
    p.add_argument("directory")
    p.add_argument("socket")
    p.add_argument("revision")
    p.add_argument("--search", action="store_true")
    args = parser.parse_args()
    if args.role == "trial" and (
        not 1 <= args.clients <= 1000
        or args.other < 20
        or not math.isfinite(args.think)
        or args.think <= 0
    ):
        parser.error(
            "trial needs 1..1000 agents, at least 20 tickets in the second workspace, and positive think time"
        )
    asyncio.run((trial if args.role == "trial" else observer)(args))


if __name__ == "__main__":
    main()
