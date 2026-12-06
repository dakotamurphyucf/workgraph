"""Compare complete planning read responses and latency on an identical durable workspace.

Pass one or more daemon executables in trial order. Each daemon reopens the
workspace seeded by the first. The client issues no retries.
"""

import argparse
import asyncio
import json
import os
from pathlib import Path
import statistics
import tempfile
import time
from types import SimpleNamespace

import production_scale as scale


CASES = {
    "context": ("ticket.context", {"ticket_id": "t-0500"}),
    "missing": ("search.query", {"text": "unlikely test needle qprz"}),
    "one-title": ("search.query", {"text": "synthetic ticket 999"}),
    "dense": ("search.query", {"text": "synthetic"}),
    "one-byte": ("search.query", {"text": "t"}),
}


def summary(samples):
    return {
        key: {
            "median_us": round(statistics.median(values)),
            "p95_us": round(sorted(values)[len(values) * 95 // 100 - 1]),
        }
        for key, values in samples.items()
    }


async def compare(binaries):
    with tempfile.TemporaryDirectory(dir="/tmp") as tmp, open(os.devnull, "w") as sink:
        root = Path(tmp)
        reference = {}
        for index, binary in enumerate(binaries):
            rpc = scale.RpcClient(
                str(root / "s"), 60, 0, SimpleNamespace(requests=sink), "trial"
            )
            daemon = scale.Daemon(
                SimpleNamespace(executable=binary, rpc_timeout=60),
                rpc,
                root,
                sink,
                group_planning_writes=True,
            )
            try:
                await daemon.start()
                if index == 0:
                    await scale.seed(
                        rpc,
                        daemon,
                        "work",
                        [scale.seed_ticket(i) for i in range(1000)]
                        + list(scale.seed_comments(1000, 12)),
                    )

                async def query(key):
                    method, params = CASES[key]
                    start = time.perf_counter_ns()
                    result = await rpc.call(
                        method,
                        {"workspace_id": "work", "limit": "5", **params},
                        record=False,
                    )
                    elapsed = (time.perf_counter_ns() - start) / 1000
                    if key in reference:
                        assert reference[key] == result, (key, binary)
                    else:
                        reference[key] = result
                    return elapsed

                idle = {key: [] for key in CASES}
                for key in CASES:
                    await query(key)
                for _ in range(50):
                    for key in CASES:
                        idle[key].append(await query(key))

                done = asyncio.Event()

                async def search():
                    while not done.is_set():
                        await query("dense")

                async with asyncio.TaskGroup() as group:
                    for _ in range(6):
                        group.create_task(search())
                    try:
                        loaded = [await query("context") for _ in range(100)]
                    finally:
                        done.set()
                print(
                    json.dumps(
                        {
                            "binary": str(binary),
                            "idle": summary(idle),
                            "under_six_searchers": summary({"context": loaded}),
                        }
                    ),
                    flush=True,
                )
            finally:
                await daemon.stop()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", nargs="+", type=Path)
    args = parser.parse_args()
    asyncio.run(compare([binary.resolve(strict=True) for binary in args.binary]))
