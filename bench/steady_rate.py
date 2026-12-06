"""Offer evenly timed local RPCs to a fresh populated workspace at a fixed rate.

Example: python3 bench/steady_rate.py /absolute/workgraph mixed 200 30
Outputs one JSON record after verifying the reads and the durable revision span.
"""

import argparse
import base64
import asyncio
from collections import Counter, defaultdict
import json
import math
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace

import production_scale as scale

MIXES = {
    "mixed": ("context", "list", "search", "writes"),
    "80-20": ("context", "list", "context", "search", "writes"),
}

# Keep the same read distribution as 80-20 and vary only the durable write.
MIXES["80-10-10"] = MIXES["80-20"] + (*MIXES["80-20"][:-1], "history")
MIXES["80-20-history"] = (*MIXES["80-20"][:-1], "history")
MIXES["planning-plus-history"] = MIXES["80-20"] * 2 + ("history",)
SESSION_COUNT = 64


def event_body(index):
    return (f"Agent transcript event {index} ".encode() + b"observation " * 171)[:2048]


async def append_history(rpc, session, index):
    payload = {
        "kind": "inline",
        "bytes_base64": base64.b64encode(event_body(index)).decode(),
    }
    return await rpc.mutate(
        "session.append",
        "work",
        f"append-{index}",
        actor=session,
        session_id=session,
        events=[
            dict(
                client_id=f"event-{index}",
                role="assistant",
                kind="message",
                phase="completed",
                payload=payload,
                searchable_text=payload,
            )
        ],
    )


async def verify_history(rpc, daemon, events):
    # Reopen from disk, then check the actual bytes associated with every
    # acknowledged event reference, including its position in its session.
    await daemon.stop()
    await daemon.start()
    for session, expected in events.items():
        workspace = {"workspace_id": "work"}
        result = await rpc.call("session.get", workspace | {"session_id": session})
        assert int(result["data"]["through"]) == len(expected)
        assert sorted(expected) == list(range(1, len(expected) + 1))
        for start in range(1, len(expected) + 1, 32):
            refs = [
                {"session_id": session, "sequence": str(i)}
                for i in range(start, min(start + 32, len(expected) + 1))
            ]
            page = await rpc.call(
                "history.payloads",
                workspace
                | {
                    "event_refs": refs,
                    "max_bytes": "1048576",
                },
            )
            items = page["data"]["items"]
            assert [item["event_ref"] for item in items] == refs
            for item in items:
                index = expected[int(item["event_ref"]["sequence"])]
                assert not item["payload"]["has_more"]
                assert base64.b64decode(
                    item["payload"]["bytes_base64"], validate=True
                ) == event_body(index)


async def measure(
    binary, mode, rate, seconds, max_in_flight, fixture_comments=2,
    search_workers=None, distinct_comments=False, queue_arrivals=False, timeline=None,
):
    with (
        tempfile.TemporaryDirectory(prefix="wg-rate-", dir="/tmp") as tmp,
        open(os.devnull, "w") as sink,
    ):
        root = Path(tmp)
        rpc = scale.RpcClient(
            str(root / "s"), 30, 0, SimpleNamespace(requests=sink), "steady"
        )
        daemon = scale.Daemon(
            SimpleNamespace(executable=binary, rpc_timeout=300),
            rpc,
            root,
            sink,
            group_planning_writes=True,
            search_workers=search_workers,
        )
        workspace = {"workspace_id": "work"}
        cycle = MIXES.get(mode, (mode,))
        try:
            await daemon.start()
            await scale.seed(
                rpc,
                daemon,
                "work",
                [scale.seed_ticket(i) for i in range(1000)]
                + list(scale.seed_comments(1000, fixture_comments)),
                search="search" in cycle,
            )

            async def head():
                return int(
                    (await rpc.call("workspace.get", workspace))["meta"][
                        "workspace_revision"
                    ]
                )

            history = defaultdict(dict)
            by_method = defaultdict(list)
            rpc_by_method = defaultdict(list)
            if "history" in cycle:
                for n in range(SESSION_COUNT):
                    session = f"agent-{n}"
                    await rpc.mutate(
                        "session.create",
                        "work",
                        f"create-{n}",
                        actor=session,
                        session_id=session,
                        title=session,
                    )
            initial = await head()
            seeded_rss = daemon.rss_bytes()
            pending = set()
            slot_freed = asyncio.Event()

            def release(task):
                pending.discard(task)
                if queue_arrivals:
                    slot_freed.set()

            revisions, timings, errors = [], [], []
            completed_by_method = Counter()
            acknowledged_head = initial
            acknowledged_at = {}
            search_lag_revisions, search_lag_seconds = [], []
            skipped = 0
            clock = asyncio.get_running_loop().time
            start = clock()
            peak = 0

            async def call(i, due):
                nonlocal acknowledged_head
                began = clock()
                method = cycle[i % len(cycle)]
                # The 80/20 mix visits all tickets for each position in its cycle.
                ticket_number = (
                    i // len(cycle)
                    if mode
                    in ("80-20", "80-10-10", "80-20-history", "planning-plus-history")
                    else i
                ) % 1000
                ticket = f"t-{ticket_number:04}"
                try:
                    if method == "writes":
                        reply = await rpc.mutate(
                            "comment.add",
                            "work",
                            f"timed-{i}",
                            actor=f"actor-{i % 64}",
                            target={"kind": "ticket", "id": ticket},
                            body=(
                                f"Reviewed {ticket} step {i}: updated artifact {i * 2654435761:016x}"
                                if distinct_comments else "Progress update"
                            ),
                        )
                        assert reply["meta"]["durable"] and reply["data"]["comment_id"]
                        revision = int(reply["meta"]["workspace_revision"])
                        revisions.append(revision)
                        acknowledged_head = max(acknowledged_head, revision)
                        acknowledged_at[revision] = clock()
                    elif method == "history":
                        session = f"agent-{(i // len(cycle)) % SESSION_COUNT}"
                        reply = await append_history(rpc, session, i)
                        assert reply["meta"]["durable"]
                        (ref,) = reply["data"]["events"]
                        assert ref["session_id"] == session
                        sequence = int(ref["sequence"])
                        assert sequence not in history[session]
                        history[session][sequence] = i
                    elif method == "context":
                        reply = await rpc.call(
                            "ticket.context",
                            workspace | {"ticket_id": ticket, "limit": "5"},
                        )
                        assert reply["data"]["ticket"]["ticket_id"] == ticket
                    elif method == "list":
                        reply = await rpc.call(
                            "ticket.list", workspace | {"limit": "5"}
                        )
                        assert len(reply["data"]["items"]) == 5
                    elif method == "load":
                        reply = await rpc.call("daemon.load")
                        assert int(reply["data"]["connections"]) >= 1
                    else:
                        prior_ack = acknowledged_head
                        reply = await rpc.call(
                            "search.query",
                            workspace
                            | {
                                "text": f"synthetic ticket {ticket_number}",
                                "limit": "5",
                            },
                        )
                        assert reply["data"]["items"]
                        indexed = int(reply["data"]["index_revision"])
                        assert indexed == int(reply["meta"]["workspace_revision"])
                        search_lag_revisions.append(max(0, prior_ack - indexed))
                        first_missing = acknowledged_at.get(indexed + 1, began)
                        search_lag_seconds.append(
                            max(0, began - first_missing) if prior_ack > indexed else 0
                        )
                    done = clock()
                    by_method[method].append(done - due)
                    rpc_by_method[method].append(done - began)
                    timings.append((due, began, done))
                    completed_by_method[method] += 1
                except (
                    OSError,
                    TimeoutError,
                    asyncio.IncompleteReadError,
                    scale.Rejected,
                ) as exc:
                    errors.append(
                        exc.kind
                        if isinstance(exc, scale.Rejected)
                        else type(exc).__name__
                    )

            async with asyncio.TaskGroup() as jobs:
                for i in range(rate * seconds):
                    due = start + i / rate
                    await asyncio.sleep(max(0, due - clock()))
                    if len(pending) >= max_in_flight:
                        if not queue_arrivals:
                            skipped += 1
                            continue
                        # The arrival sequence is deterministic. Its index and due
                        # time represent the FIFO without creating a task per waiter.
                        slot_freed.clear()
                        await slot_freed.wait()
                    task = jobs.create_task(call(i, due))
                    pending.add(task)
                    task.add_done_callback(release)
                    peak = max(peak, len(pending))
            end = clock()
            final = await head()
            assert sorted(revisions) == list(range(initial + 1, final + 1))
            assert len(timings) + len(errors) + skipped == rate * seconds

            end_rss = daemon.rss_bytes()
            if "history" in cycle:
                await verify_history(rpc, daemon, history)

            def percentile(values, fraction):
                return (
                    round(
                        sorted(values)[math.ceil(len(values) * fraction) - 1] * 1000, 2
                    )
                    if values
                    else None
                )

            latency = [done - due for due, _, done in timings]
            if timeline:
                if errors or skipped:
                    raise ValueError("A complete arrival timeline requires every call to succeed")
                buckets = [
                    {"started": 0, "finished": 0, "queue_delta": 0, "wait": [], "rpc": []}
                    for _ in range(max(seconds, math.floor(end - start) + 1))
                ]
                for due, began, done in timings:
                    begun_bucket = buckets[math.floor(began - start)]
                    begun_bucket["started"] += 1
                    begun_bucket["wait"].append(max(0, began - due))
                    if began > due:
                        buckets[math.floor(due - start)]["queue_delta"] += 1
                        begun_bucket["queue_delta"] -= 1
                    done_bucket = buckets[math.floor(done - start)]
                    done_bucket["finished"] += 1
                    done_bucket["rpc"].append(done - began)
                started = finished = queued = 0
                with timeline.open("w") as output:
                    for second, bucket in enumerate(buckets, 1):
                        started += bucket["started"]
                        finished += bucket["finished"]
                        queued += bucket["queue_delta"]
                        print(json.dumps(dict(
                            second=second, monotonic_start=start,
                            queued=queued,
                            in_flight=started-finished, finished=bucket["finished"],
                            wait_p95_ms=percentile(bucket["wait"], .95),
                            rpc_p95_ms=percentile(bucket["rpc"], .95),
                        )), file=output)
            halves = [
                [
                    done - due
                    for due, _, done in timings
                    if (due - start < seconds / 2) == first
                ]
                for first in (True, False)
            ]
            print(
                json.dumps(
                    dict(
                        mode=mode,
                        offered_rps=rate,
                        fixture_comments=fixture_comments,
                        search_workers=search_workers,
                        distinct_comments=distinct_comments,
                        seeded_rss_bytes=seeded_rss,
                        final_rss_bytes=end_rss,
                        search_lag_revisions_p95=(
                            sorted(search_lag_revisions)[math.ceil(.95 * len(search_lag_revisions)) - 1]
                            if search_lag_revisions else None
                        ),
                        search_lag_ms_p95=percentile(search_lag_seconds, .95),
                        search_lag_ms_max=round(max(search_lag_seconds, default=0) * 1000, 2),
                        max_in_flight=max_in_flight,
                        seconds=seconds,
                        completed=len(timings),
                        completed_by_deadline=sum(done <= start + seconds for _, _, done in timings),
                        queue_arrivals=queue_arrivals,
                        completed_by_method=completed_by_method,
                        rps=round(len(timings) / max(seconds, end - start), 2),
                        recovered_history_events=sum(map(len, history.values())),
                        method_p95_ms={
                            k: percentile(v, 0.95) for k, v in by_method.items()
                        },
                        method_rpc_p95_ms={
                            k: percentile(v, 0.95) for k, v in rpc_by_method.items()
                        },
                        errors=errors[:3],
                        error_count=len(errors),
                        skipped=skipped,
                        p95_ms=percentile(latency, 0.95),
                        p99_ms=percentile(latency, 0.99),
                        half_p95_ms=[percentile(s, 0.95) for s in halves],
                        peak=peak,
                        dispatch_lag_p95_ms=percentile(
                            [began - due for due, began, _ in timings], 0.95
                        ),
                        drain_ms=round(max(0, end - start - seconds) * 1000, 2),
                    )
                ),
                flush=True,
            )
        finally:
            await daemon.stop()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument(
        "mode", choices=("context", "writes", *MIXES, "search", "list", "load")
    )
    parser.add_argument("rate", type=int)
    parser.add_argument("seconds", type=int)
    parser.add_argument("--max-in-flight", type=int, default=128)
    parser.add_argument("--queue-arrivals", action="store_true",
                        help="retain all scheduled calls in FIFO order when the client is full")
    parser.add_argument("--timeline", type=Path,
                        help="write one-second completion and backlog counts for a queued trial")
    parser.add_argument("--fixture-comments", type=int, default=2, help="initial comments per ticket")
    parser.add_argument("--search-workers", type=int, choices=(1, 2))
    parser.add_argument(
        "--distinct-comments", action="store_true",
        help="write different progress text on every mutation",
    )
    args = parser.parse_args()
    if args.timeline and not args.queue_arrivals:
        parser.error("--timeline requires --queue-arrivals")
    if args.fixture_comments < 0:
        parser.error("fixture comments must be nonnegative")
    if min(args.rate, args.seconds, args.max_in_flight) < 1:
        parser.error("rate, seconds and max-in-flight must be positive integers")
    asyncio.run(
        measure(
            args.binary.resolve(strict=True),
            args.mode,
            args.rate,
            args.seconds,
            args.max_in_flight,
            args.fixture_comments,
            args.search_workers,
            args.distinct_comments,
            args.queue_arrivals,
            args.timeline,
        )
    )
