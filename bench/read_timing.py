"""Measure the populated 400-read/100-append qualification and join read stages."""

import argparse
import asyncio
import base64
import collections
import json
import math
import sys
import tempfile
import time
from pathlib import Path
from types import SimpleNamespace

import production_scale as scale
from steady_rate import event_body, verify_history

WORKSPACE = {"workspace_id": "work"}
PATTERN = (
    "ticket.context",
    "ticket.list",
    "ticket.context",
    "search.query",
    "session.append",
)
TRACED = frozenset(("ticket.context", "search.query"))


def event(number):
    body = {
        "kind": "inline",
        "bytes_base64": base64.b64encode(event_body(number)).decode(),
    }
    return dict(
        client_id=f"e{number}",
        role="assistant",
        kind="message",
        phase="completed",
        payload=body,
        searchable_text=body,
    )


def percentile(values, quantile):
    ordered = sorted(values)
    return ordered[math.ceil(len(ordered) * quantile) - 1]


def distributions(values):
    return {f"p{q}": round(percentile(values, q / 100), 4) for q in (50, 95, 99)}


async def run(args, root, daemon_log, request_log):
    rpc = scale.RpcClient(
        str(root / "s"), 100, 0, SimpleNamespace(requests=request_log), "ingest"
    )
    daemon = scale.Daemon(
        SimpleNamespace(executable=args.executable, rpc_timeout=300),
        rpc,
        root,
        daemon_log,
        group_planning_writes=True,
    )
    history = collections.defaultdict(dict)

    async def append(session, numbers):
        answer = await rpc.mutate(
            "session.append",
            "work",
            f"m{numbers[0]}",
            actor=session,
            session_id=session,
            events=[event(i) for i in numbers],
        )
        refs = answer["data"]["events"]
        assert answer["meta"]["durable"] and len(refs) == len(numbers)
        for number, ref in zip(numbers, refs):
            sequence = int(ref["sequence"])
            assert ref["session_id"] == session and sequence not in history[session]
            history[session][sequence] = number

    async def warm_history(session):
        scope = {"session_id": session} if session else {}
        params = WORKSPACE | scope | {"text": "uniquely-absent-literal", "limit": "5"}
        result = (await rpc.call("history.search", params, timeout=300))["data"]
        assert (
            result["index_complete"] and not result["items"] and not result["has_more"]
        )

    latencies = collections.defaultdict(list)
    errors = collections.Counter()
    skips = collections.Counter()
    attempts = collections.Counter()
    issued = {}
    try:
        await daemon.start()
        await scale.seed(
            rpc,
            daemon,
            "work",
            [scale.seed_ticket(i) for i in range(1000)]
            + list(scale.seed_comments(1000, 2)),
        )
        sessions = [f"agent-{i}" for i in range(64)]
        for name in sessions + ["large"]:
            await rpc.mutate(
                "session.create",
                "work",
                "new-" + name,
                actor=name,
                session_id=name,
                title=name,
            )
        if not args.smoke:
            for i in range(0, 16384, 64):
                name = "large" if i < 8192 else sessions[(i // 64) % 64]
                await append(name, range(i, i + 64))
            await warm_history(None)
            for scope in (None, "large"):
                for _ in range(5):
                    await warm_history(scope)
        if args.trace:
            rpc.read_timing = {}

        async def execute(method, ordinal, due):
            started = time.monotonic_ns()
            # RpcClient assigns this ID before its first suspension.
            request_id = str(rpc.request_number + 1)
            try:
                if method == "ticket.context":
                    ticket = f"t-{ordinal % 1000:04}"
                    result = await rpc.call(
                        method, WORKSPACE | {"ticket_id": ticket, "limit": "5"}
                    )
                    assert result["data"]["ticket"]["ticket_id"] == ticket
                elif method == "ticket.list":
                    result = await rpc.call(method, WORKSPACE | {"limit": "5"})
                    assert len(result["data"]["items"]) == 5
                elif method == "search.query":
                    text = f"synthetic ticket {ordinal % 1000}"
                    result = await rpc.call(
                        method, WORKSPACE | {"text": text, "limit": "5"}
                    )
                    assert result["data"]["items"]
                else:
                    await append(sessions[ordinal % 64], [1000000 + ordinal])
                done = time.monotonic_ns()
                latencies[method].append((done - due) / 1e6)
                if args.trace and method in TRACED:
                    issued[request_id] = dict(
                        method=method,
                        due=due,
                        task_start=started,
                        done=done,
                        **rpc.read_timing.pop(request_id),
                    )
            except (scale.Rejected, OSError, TimeoutError) as exc:
                errors[method, str(getattr(exc, "kind", type(exc).__name__))] += 1
                if args.trace and method in TRACED:
                    rpc.read_timing.pop(request_id, None)

        pending = set()
        origin = time.monotonic_ns()
        async with asyncio.TaskGroup() as group:
            for arrival in range(500 * args.duration):
                due = origin + arrival * 2_000_000
                await asyncio.sleep(max(0, (due - time.monotonic_ns()) / 1e9))
                method = PATTERN[arrival % len(PATTERN)]
                ordinal = attempts[method]
                attempts[method] += 1
                if len(pending) >= 128:
                    skips[method] += 1
                    continue
                task = group.create_task(execute(method, ordinal, due))
                pending.add(task)
                task.add_done_callback(pending.discard)
        elapsed = max(args.duration, (time.monotonic_ns() - origin) / 1e9)
        if args.trace:
            assert not rpc.read_timing
            rpc.read_timing = None
        assert all(
            len(latencies[method])
            + skips[method]
            + sum(value for (failed, _), value in errors.items() if failed == method)
            == count
            for method, count in attempts.items()
        )
        await verify_history(rpc, daemon, history)
    finally:
        await daemon.stop()
    return (
        dict(
            elapsed_s=round(elapsed, 4),
            verified_events=sum(map(len, history.values())),
            offered=dict(attempts),
            completed={m: len(v) for m, v in latencies.items()},
            skipped=dict(skips),
            errors={
                f"{method} {reason}": count
                for (method, reason), count in errors.items()
            },
            elapsed_ms={m: distributions(v) for m, v in latencies.items() if v},
        ),
        issued,
    )


COMMON_START = (
    ("arrival", "due", "task_start"),
    ("client_prepare", "task_start", "connect_start"),
    ("connect", "connect_start", "connect_done"),
    ("client_send_setup", "connect_done", "send_start"),
    ("request_io", "send_start", "body_read"),
    ("request_decode", "body_read", "envelope_ready"),
)
COMMON_END = (
    ("response_project_validate", "result_ready", "project_done"),
    ("frame_encode", "project_done", "encoded"),
    ("reply_io", "encoded", "reply_read"),
    ("client_decode", "reply_read", "reply_decoded"),
    ("client_resume", "reply_decoded", "done"),
)
CONTEXT = (
    (
        "admission",
        "envelope_ready",
        lambda t: "direct" if "direct" in t else "serial_queue",
    ),
    (
        "serial_queue_or_direct",
        lambda t: "direct" if "direct" in t else "serial_queue",
        "dispatch_start",
    ),
    ("dispatch_validate_capture", "dispatch_start", "context_start"),
    ("inner_decode", "context_start", "assemble_start"),
    ("assemble", "assemble_start", "fit_start"),
    ("typed_result_fit", "fit_start", "context_done"),
    ("dispatch_return", "context_done", "result_ready"),
)
SEARCH = (
    ("admission", "envelope_ready", "slot_wait"),
    ("search_slot", "slot_wait", "slot_got"),
    ("capture_queue", "slot_got", "capture_start"),
    ("capture", "capture_start", "capture_done"),
    ("capture_resume", "capture_done", "executor_submit"),
    ("executor_wait", "executor_submit", "search_start"),
    ("inner_decode", "search_start", "documents_start"),
    ("documents", "documents_start", "matches_start"),
    ("match_rank", "matches_start", "matches_done"),
    ("assemble", "matches_done", "fit_start"),
    ("typed_result_fit", "fit_start", "search_done"),
    ("executor_return", "search_done", "result_ready"),
)


def read_server_log(path):
    marks = {}
    for line in path.read_text().splitlines():
        if line.startswith("read-timing "):
            _, request_id, *fields = line.split()
            if request_id in marks:
                raise ValueError(f"Duplicate server row for {request_id}")
            marks[request_id] = {
                k: int(v) for k, v in (field.split("=") for field in fields)
            }
    return marks


def phases(row, stages):
    result = {}
    for name, first, last in stages:
        start = row[first(row) if callable(first) else first]
        stop = row[last(row) if callable(last) else last]
        # Deadline scheduling retains any early arrival as an observed signed span.
        if stop < start and name != "arrival":
            raise ValueError(
                f"Non-monotonic {name} for {row['request_id']}: {stop - start} ns"
            )
        result[name] = stop - start
    return result


def attribute(rows, method, spans):
    """Rank by end to end, then aggregate every column on the same requests."""
    stages = [row["stages_ns"] for row in rows]
    elapsed = [row["done"] - row["due"] for row in rows]
    measurements = tuple(stages[0])
    tail = sorted(range(len(rows)), key=elapsed.__getitem__, reverse=True)
    results = dict(
        count=len(rows),
        elapsed_ms=distributions([v / 1e6 for v in elapsed]),
        stage_ms={
            name: distributions([row[name] / 1e6 for row in stages])
            for name in measurements
        },
        response_bytes=distributions([row["response_bytes"] for row in rows]),
        connect_attempts=sum(row["connect_attempts"] for row in rows),
    )
    if method == "ticket.context":
        results["routes"] = dict(collections.Counter(row["route"] for row in rows))
    for label, fraction in (("slowest_5pct", 0.05), ("slowest_1pct", 0.01)):
        indices = tail[: math.ceil(len(rows) * fraction)]
        averages = {
            name: round(sum(stages[i][name] for i in indices) / len(indices) / 1e6, 4)
            for name in measurements
        }
        average = round(sum(elapsed[i] for i in indices) / len(indices) / 1e6, 4)
        results[label] = dict(
            count=len(indices), mean_end_to_end_ms=average, mean_ms=averages
        )
        if method == "ticket.context":
            results[label]["routes"] = dict(
                collections.Counter(rows[i]["route"] for i in indices)
            )
    assert all(sum(stage.values()) == elapsed[i] for i, stage in enumerate(stages))
    results["residual_ns"] = max(
        abs(sum(stage.values()) - elapsed[i]) for i, stage in enumerate(stages)
    )
    results["derived_stage_ms"] = {
        name: distributions([(row[stop] - row[start]) / 1e6 for row in rows])
        for name, start, stop in spans
    }
    return results


def join(issued, server):
    rows_by_method = collections.defaultdict(list)
    for request_id, client in issued.items():
        row = client | server[request_id] | {"request_id": request_id}
        method = row["method"]
        if method == "ticket.context":
            row["route"] = "direct" if "direct" in row else "serial"
        row["stages_ns"] = phases(
            row,
            COMMON_START
            + (CONTEXT if method == "ticket.context" else SEARCH)
            + COMMON_END,
        )
        rows_by_method[method].append(row)
    traced = {
        "ticket.context": [("query", "context_start", "context_done")],
        "search.query": [
            ("query", "search_start", "search_done"),
            ("documents_and_matching", "documents_start", "matches_done"),
        ],
    }
    return {
        method: attribute(rows, method, traced[method])
        for method, rows in rows_by_method.items()
    }, rows_by_method


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=lambda path: Path(path).resolve(strict=True))
    parser.add_argument("output", type=Path)
    parser.add_argument(
        "--trace", action="store_true", help="require the diagnostic build"
    )
    parser.add_argument("--duration", type=int, default=30)
    parser.add_argument(
        "--smoke", action="store_true", help="skip transcript prepopulation"
    )
    args = parser.parse_args()
    if args.duration <= 0 or sys.platform != "linux":
        parser.error("this experiment requires Linux and positive --duration")
    if args.trace and not hasattr(scale.RpcClient("", 0, 0, None, ""), "read_timing"):
        parser.error("--trace requires applying bench/read_timing.patch to this source")
    args.output.mkdir(parents=True, exist_ok=False)
    log_path = args.output / "daemon.log"
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="wg-read-time-") as root:
        with log_path.open("w") as log, open("/dev/null", "w") as requests:
            report, issued = asyncio.run(run(args, Path(root), log, requests))
    if args.trace:
        report["attribution"], rows = join(issued, read_server_log(log_path))
        with (args.output / "joined.jsonl").open("w") as stream:
            for group in rows.values():
                for row in group:
                    print(json.dumps(row), file=stream)
    (args.output / "summary.json").write_text(json.dumps(report, indent=2) + "\n")
    print(json.dumps(report))


if __name__ == "__main__":
    main()
