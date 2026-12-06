"""Compare separate durable comment writes with one transaction per caller.

Use Python 3.11+. Each run seeds 1,000 tickets and two comments per ticket.
Every caller starts with the same four ready-to-send comments on its own
ticket. The two modes change how those operations are packaged.
"""

import argparse
import asyncio
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import platform
import tempfile
import time

from production_scale import (
    Daemon,
    Report,
    RpcClient,
    distribution,
    hardware,
    milliseconds,
    seed,
    seed_comments,
    seed_ticket,
    summarize,
)


WORKSPACE = "batch-bench"
TICKETS = 1000
SEED_COMMENTS = 2
COMMENTS_PER_CALLER = 4


def options():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("directory", type=Path, help="Fresh absolute output directory.")
    parser.add_argument("--mode", choices=["separate", "batched"], required=True)
    parser.add_argument("--clients", type=int, default=500)
    parser.add_argument("--connect-retries", type=int, default=16,
                        help="Retry transient connection failures before sending bytes.")
    parser.add_argument("--rpc-timeout", type=float, default=60, help="Seconds per RPC.")
    args = parser.parse_args()
    if not args.directory.is_absolute():
        parser.error("output directory must be absolute")
    if not 1 <= args.clients <= TICKETS:
        parser.error(f"clients must be from 1 to {TICKETS}")
    if args.connect_retries < 0 or not (math.isfinite(args.rpc_timeout) and args.rpc_timeout > 1):
        parser.error("require nonnegative connect retries and a finite RPC timeout above one second")
    args.executable = args.executable.resolve(strict=True)
    return args


def comments_for(index):
    ticket_id = f"t-{index:04}"
    return [
        dict(comment_id=f"measured-{index:04}-{part}",
             target=dict(kind="ticket", id=ticket_id),
             body=f"Measured checklist item {part} for {ticket_id}.")
        for part in range(COMMENTS_PER_CALLER)
    ]


def requests_for(index, mode, comments):
    identity = dict(workspace_id=WORKSPACE, actor_id=f"writer-{index:04}")
    if mode == "batched":
        operations = [dict(method="comment.add", params=comment) for comment in comments]
        return [("transaction.apply", dict(identity, mutation_id="bundle", operations=operations))]
    return [("comment.add", dict(identity, mutation_id=f"part-{part}", **comment))
            for part, comment in enumerate(comments)]


async def revision(rpc):
    response = await rpc.call("workspace.get", dict(workspace_id=WORKSPACE), record=False)
    return int(response["meta"]["workspace_revision"])


def verify_acknowledgements(receipts, comments, mode):
    if mode == "batched":
        results = receipts[0]["data"]["results"]
        if any(result["method"] != "comment.add" for result in results):
            raise ValueError("unexpected method in transaction result")
        actual_ids = [result["data"]["comment_id"] for result in results]
    else:
        actual_ids = [receipt["data"]["comment_id"] for receipt in receipts]
    if actual_ids != [comment["comment_id"] for comment in comments]:
        raise ValueError("comment acknowledgements differ from the submitted operations")
    if any(receipt["meta"]["durable"] is not True for receipt in receipts):
        raise ValueError("missing durable acknowledgement")


async def measure(rpc, callers, mode):
    initial_revision = await revision(rpc)
    ready = asyncio.Event()

    async def writer(requests):
        await ready.wait()
        receipts = [await rpc.call(method, params) for method, params in requests]
        return time.perf_counter(), receipts

    async with asyncio.TaskGroup() as group:
        tasks = [group.create_task(writer(requests)) for _, requests in callers]
        began = time.perf_counter()
        ready.set()
    results = [task.result() for task in tasks]
    completions = [milliseconds(began, until=finished) for finished, _ in results]
    receipts = [received for _, received in results]
    for (comments, _), received in zip(callers, receipts, strict=True):
        verify_acknowledgements(received, comments, mode)

    revisions = [int(receipt["meta"]["workspace_revision"])
                 for received in receipts for receipt in received]
    head = initial_revision + len(revisions)
    if sorted(revisions) != list(range(initial_revision + 1, head + 1)) or await revision(rpc) != head:
        raise ValueError("acknowledgements do not cover the exact committed revisions")

    elapsed = max(completions)
    operations = len(callers) * COMMENTS_PER_CALLER
    rpc.report.emit("batching", mode=mode, callers=len(callers), elapsed_ms=elapsed,
                    comments=operations, commits=len(revisions), initial_revision=initial_revision,
                    final_revision=head, comments_per_second=operations * 1000 / elapsed,
                    caller_completion_ms=distribution(completions), rpcs=summarize(rpc.samples))
    return head, receipts


async def verify_recovered(rpc, callers, head, receipts):
    if await revision(rpc) != head:
        raise ValueError("recovered planning head differs from the acknowledged head")
    for (comments, requests), expected in zip(callers, receipts, strict=True):
        for (method, params), receipt in zip(requests, expected, strict=True):
            replay = await rpc.call(method, params, record=False)
            if replay != receipt:
                raise ValueError(f"recovered receipt changed for {params['actor_id']}")
        target = comments[0]["target"]
        author = requests[0][1]["actor_id"]
        comment_count = SEED_COMMENTS + COMMENTS_PER_CALLER
        result = await rpc.call(
            "comment.list",
            dict(workspace_id=WORKSPACE, target=target, limit=str(comment_count)),
            record=False,
        )
        page = result["data"]
        actual = {item["comment_id"]: (item["body"], item["author_id"]) for item in page["items"]}
        if (len(actual) != comment_count or page["remaining"] != "0"
                or any(actual.get(comment["comment_id"]) != (comment["body"], author)
                       for comment in comments)):
            raise ValueError(f"recovered comments differ for {target['id']}")
    if await revision(rpc) != head:
        raise ValueError("exact retries advanced the planning head")
    rpc.report.emit("recovered", revision=head, comments=len(callers) * COMMENTS_PER_CALLER,
                    exact_receipts=sum(map(len, receipts)))


async def run(args, report):
    report.emit("environment", mode=args.mode, clients=args.clients, tickets=TICKETS,
                fixture_comments=TICKETS * SEED_COMMENTS, comments_per_caller=COMMENTS_PER_CALLER,
                connect_retries=args.connect_retries, rpc_timeout=args.rpc_timeout,
                executable_sha256=sha256(args.executable.read_bytes()).hexdigest(),
                platform=platform.platform(), hardware=hardware(), cpus=os.cpu_count(),
                python=platform.python_version(), transport="fresh local Unix stream per RPC")
    with tempfile.TemporaryDirectory(prefix="wg-batch-") as socket_dir, (
        args.directory / "daemon.log"
    ).open("xb") as log:
        address = str(Path(socket_dir) / "s")
        setup = RpcClient(address, args.rpc_timeout, 0, report, "setup")
        daemon = Daemon(args, setup, args.directory, log)
        try:
            await daemon.start()
            operations = [seed_ticket(index) for index in range(TICKETS)]
            operations.extend(seed_comments(TICKETS, SEED_COMMENTS))
            await seed(setup, daemon, WORKSPACE, operations)
            callers = []
            for index in range(args.clients):
                comments = comments_for(index)
                callers.append((comments, requests_for(index, args.mode, comments)))
            rpc = RpcClient(address, args.rpc_timeout, args.connect_retries, report, args.mode)
            head, receipts = await measure(rpc, callers, args.mode)
            await daemon.stop()
            await daemon.start()
            await verify_recovered(rpc, callers, head, receipts)
        finally:
            await daemon.stop()


def main():
    args = options()
    args.directory.mkdir(mode=0o700)
    with ((args.directory / "measurements.jsonl").open("x") as measurements,
          (args.directory / "requests.jsonl").open("x") as requests):
        asyncio.run(run(args, Report(measurements, requests, None)))


if __name__ == "__main__":
    main()
