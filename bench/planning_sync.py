"""Count syncs in a single durable planning RPC and in naturally arriving bursts.

On Linux build the syscall tracer with:
  cc -O2 -Wall -shared -fPIC bench/planning_sync_trace.c -ldl -o /tmp/wg-sync.so
  python3 bench/planning_sync.py DAEMON /tmp/wg-sync.so
Run once per binary. The uninstrumented paced benchmark is bench/steady_rate.py.
"""

import argparse
import asyncio
from collections import Counter
import json
import os
from pathlib import Path
import struct
import tempfile
from types import SimpleNamespace
from unittest.mock import patch

import production_scale as scale


def group_sizes(path, offset):
    sizes = []
    with path.open("rb") as file:
        file.seek(offset)
        while header := file.read(48):
            magic, size, complement, _ = struct.unpack(">8sII32s", header)
            assert magic == b"WGSEG001" and size ^ complement == 0xFFFFFFFF
            body = file.read(size)
            (count,) = struct.unpack_from(">I", body)
            cursor = 4
            members = 0
            for _ in range(count):
                kind, _, length = struct.unpack_from(">B32sI", body, cursor)
                members += kind == 1
                cursor += 37 + length
            assert cursor == len(body) and file.read(8) == b"WGEND001"
            sizes.append(members)
    return sizes


async def measure(executable, tracer):
    with (
        tempfile.TemporaryDirectory(prefix="wg-sync-") as tmp,
        open(os.devnull, "w") as sink,
    ):
        root = Path(tmp)
        arm, trace = root / "armed", root / "sync.tsv"
        client = scale.RpcClient(
            str(root / "s"), 30, 0, SimpleNamespace(requests=sink), "sync"
        )
        daemon = scale.Daemon(
            SimpleNamespace(executable=executable, rpc_timeout=60),
            client,
            root,
            sink,
            group_planning_writes=True,
        )
        with patch.dict(
            os.environ,
            {
                "LD_PRELOAD": str(tracer),
                "EIO_BACKEND": "posix",
                "WG_SYNC_ARM": str(arm),
                "WG_SYNC_TRACE": str(trace),
            },
        ):
            try:
                await daemon.start()
                await scale.seed(client, daemon, "work", [scale.seed_ticket(0)])
                journal = root / "work" / "planning.journal.v1.wgs"
                target = {"kind": "ticket", "id": "t-0000"}

                async def observe(label, operations):
                    revisions_before = (
                        await client.call("workspace.get", {"workspace_id": "work"})
                    )["meta"]
                    start = journal.stat().st_size if journal.exists() else 0
                    client.samples.clear()
                    trace.write_text("")
                    arm.touch()
                    try:
                        replies = await asyncio.gather(*operations)
                    finally:
                        arm.unlink()
                    assert all(r["meta"]["durable"] for r in replies)
                    revisions = sorted(
                        int(r["meta"]["workspace_revision"]) for r in replies
                    )
                    first = int(revisions_before["workspace_revision"]) + 1
                    assert revisions == list(range(first, first + len(replies)))
                    syncs = [
                        (int(ns) / 1e6, Path(path))
                        for ns, path in (
                            row.split("\t", 1) for row in trace.read_text().splitlines()
                        )
                    ]
                    assert syncs, "no fsync intercepted"
                    groups = group_sizes(journal, start) if journal.exists() else None
                    if groups is not None:
                        assert sum(groups) == len(replies)
                    print(
                        json.dumps(
                            dict(
                                operation=label,
                                replies=len(replies),
                                syncs=len(syncs),
                                groups=groups,
                                sync_ms=scale.distribution([ms for ms, _ in syncs]),
                                paths=Counter(
                                    path.name.split(".tmp-")[0]
                                    if path.parent.name != "transactions"
                                    else "transaction"
                                    for _, path in syncs
                                ),
                                rpc_ms=scale.distribution(
                                    [s.elapsed_ms for s in client.samples]
                                ),
                            )
                        ),
                        flush=True,
                    )

                await observe(
                    "ticket.update",
                    [
                        client.mutate(
                            "ticket.update",
                            "work",
                            "edit",
                            ticket_id="t-0000",
                            expected_revision="1",
                            title="Updated",
                        )
                    ],
                )
                await observe(
                    "fact.put",
                    [
                        client.call(
                            "fact.put",
                            dict(
                                workspace_id="work",
                                actor_id="bench-admin",
                                mutation_id="fact",
                                scope=target,
                                key="result",
                                expected_revision="0",
                                value="ok",
                            ),
                        )
                    ],
                )
                await observe(
                    "resource.put_text",
                    [
                        client.mutate(
                            "resource.put_text",
                            "work",
                            "asset",
                            resource_id="doc",
                            expected_revision="0",
                            title="Doc",
                            text="new bytes",
                        )
                    ],
                )
                await observe(
                    "transaction.apply",
                    [
                        client.mutate(
                            "transaction.apply",
                            "work",
                            "assets",
                            operations=[
                                {
                                    "method": "resource.put_text",
                                    "params": {
                                        "resource_id": f"f{i}",
                                        "title": "Doc",
                                        "text": f"distinct {i}",
                                        "expected_revision": "0",
                                    },
                                }
                                for i in range(5)
                            ],
                        )
                    ],
                )
                for index, count in enumerate([1, 50, 50, 50, 50, 50]):
                    await observe(
                        f"comment.add x{count}",
                        [
                            client.mutate(
                                "comment.add",
                                "work",
                                f"write-{index}-{i}",
                                target=target,
                                body=f"note {index} {i}",
                            )
                            for i in range(count)
                        ],
                    )
            finally:
                await daemon.stop()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", type=Path)
    parser.add_argument("tracer", type=Path)
    args = parser.parse_args()
    asyncio.run(
        measure(args.binary.resolve(strict=True), args.tracer.resolve(strict=True))
    )
