"""Offer evenly timed local RPCs to a fresh populated workspace at a fixed rate.

Example: python3 bench/steady_rate.py /absolute/workgraph mixed 200 30
Outputs one JSON record after verifying the reads and the durable revision span.
"""

import argparse
import asyncio
from collections import Counter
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


async def measure(binary, mode, rate, seconds, max_in_flight):
    with (
        tempfile.TemporaryDirectory(prefix="wg-rate-", dir="/tmp") as tmp,
        open(os.devnull, "w") as sink,
    ):
        root = Path(tmp)
        rpc = scale.RpcClient(
            str(root / "s"), 30, 0, SimpleNamespace(requests=sink), "steady"
        )
        daemon = scale.Daemon(
            SimpleNamespace(executable=binary, rpc_timeout=30),
            rpc,
            root,
            sink,
            group_planning_writes=True,
        )
        workspace = {"workspace_id": "work"}
        try:
            await daemon.start()
            await scale.seed(
                rpc,
                daemon,
                "work",
                [scale.seed_ticket(i) for i in range(1000)]
                + list(scale.seed_comments(1000, 2)),
            )

            async def head():
                return int(
                    (await rpc.call("workspace.get", workspace))["meta"][
                        "workspace_revision"
                    ]
                )

            initial = await head()
            pending = set()
            revisions, timings, errors = [], [], []
            completed_by_method = Counter()
            skipped = 0
            clock = asyncio.get_running_loop().time
            start = clock()
            peak = 0

            async def call(i, due):
                began = clock()
                cycle = MIXES.get(mode, (mode,))
                method = cycle[i % len(cycle)]
                # The 80/20 mix visits all tickets for each position in its cycle.
                ticket_number = (i // len(cycle) if mode == "80-20" else i) % 1000
                ticket = f"t-{ticket_number:04}"
                try:
                    if method == "writes":
                        reply = await rpc.mutate(
                            "comment.add",
                            "work",
                            f"timed-{i}",
                            actor=f"actor-{i % 64}",
                            target={"kind": "ticket", "id": ticket},
                            body="Progress update",
                        )
                        assert reply["meta"]["durable"] and reply["data"]["comment_id"]
                        revisions.append(int(reply["meta"]["workspace_revision"]))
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
                        reply = await rpc.call(
                            "search.query",
                            workspace
                            | {
                                "text": f"synthetic ticket {ticket_number}",
                                "limit": "5",
                            },
                        )
                        assert reply["data"]["items"]
                    timings.append((due, began, clock()))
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
                        skipped += 1
                        continue
                    task = jobs.create_task(call(i, due))
                    pending.add(task)
                    task.add_done_callback(pending.discard)
                    peak = max(peak, len(pending))
            end = clock()
            final = await head()
            assert sorted(revisions) == list(range(initial + 1, final + 1))
            assert len(timings) + len(errors) + skipped == rate * seconds

            def percentile(values, fraction):
                return (
                    round(
                        sorted(values)[math.ceil(len(values) * fraction) - 1] * 1000, 2
                    )
                    if values
                    else None
                )

            latency = [done - due for due, _, done in timings]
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
                        max_in_flight=max_in_flight,
                        seconds=seconds,
                        completed=len(timings),
                        completed_by_method=completed_by_method,
                        rps=round(len(timings) / max(seconds, end - start), 2),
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
    args = parser.parse_args()
    if min(args.rate, args.seconds, args.max_in_flight) < 1:
        parser.error("rate, seconds and max-in-flight must be positive integers")
    asyncio.run(
        measure(
            args.binary.resolve(strict=True),
            args.mode,
            args.rate,
            args.seconds,
            args.max_in_flight,
        )
    )
