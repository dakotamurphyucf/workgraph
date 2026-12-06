"""Sweep grouped durable planning writes under closed-loop socket load.

Example (the output directory must be new):
  python3 bench/planning_group_capacity.py --exe _build/default/bin/main.exe \
    --root /tmp/wg-capacity --group-limits 16,64,256,1024 --clients 256 --seconds 180

Each matrix cell starts a new daemon and independent workspaces. Writers have
one RPC outstanding per client. A workspace rolls over before its retention
limits. Rollover time is inside the window; initial setup and final drain are
outside. Afterward the probe streams checksummed frames and verifies every
durable response against its transaction in the journal. Temporary workspace
data is removed, leaving one JSONL summary and daemon log per case.

For short Linux diagnostics, compile bench/planning_sync_trace.c as shown in
bench/planning_sync.py and pass --sync-tracer /tmp/wg-sync.so. Traced runs
include tracer overhead and should be reported separately.
"""

import argparse
from array import array
import asyncio
from collections import Counter
from dataclasses import dataclass
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import resource
import struct
import subprocess
import tempfile
import time
from types import SimpleNamespace

import production_scale as scale


MIB = 1024 * 1024
HEADER = struct.Struct(">8sII32s")
ENTRY = struct.Struct(">B32sI")
PHASE_FLAG = 1 << 30
ACTOR_STRIDE = 1024
JOURNAL_PREFIX = "planning.journal.v1"
CONNECTION_CEILING = 1280


def csv_ints(value):
    try:
        values = [int(item) for item in value.split(",")]
    except ValueError as exc:
        raise argparse.ArgumentTypeError("supply comma-separated integers") from exc
    if not values or len(values) != len(set(values)):
        raise argparse.ArgumentTypeError("supply one or more distinct integers")
    return values


def options():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("--exe", type=Path, required=True)
    parser.add_argument("--root", type=Path, required=True)
    parser.add_argument("--group-limits", type=csv_ints, default=[16, 64, 256, 1024])
    parser.add_argument("--clients", type=csv_ints, default=[256])
    parser.add_argument("--seconds", type=float, default=180)
    parser.add_argument("--warmup", type=float, default=5)
    parser.add_argument("--epoch-writes", type=int, default=60000)
    parser.add_argument("--targets", type=int, default=32)
    parser.add_argument("--comment-bytes", type=int, default=64)
    parser.add_argument("--transaction-bytes", type=int)
    parser.add_argument("--group-bytes", type=int)
    parser.add_argument("--observe-every", type=float, default=0.5)
    parser.add_argument("--rpc-timeout", type=float, default=75)
    parser.add_argument("--connect-retries", type=int, default=8)
    parser.add_argument("--sync-tracer", type=Path)
    args = parser.parse_args()
    args.exe, args.root = args.exe.resolve(), args.root.resolve()
    if not os.access(args.exe, os.X_OK):
        parser.error("--exe must be executable")
    if not all(1 <= n <= 1024 for n in args.group_limits + args.clients):
        parser.error("group limits and concurrency must be in 1..1024")
    if not (
        0 < args.epoch_writes <= 90000
        and 1 <= args.targets <= 1024
        and 1 <= args.comment_bytes <= 65536
    ):
        parser.error(
            "require epoch writes in 1..90000, targets in 1..1024, "
            "and comment bytes in 1..65536"
        )
    intervals = (args.seconds, args.warmup, args.observe_every, args.rpc_timeout)
    if (
        not all(map(math.isfinite, intervals))
        or args.seconds <= 0
        or args.warmup < 0
        or args.observe_every <= 0
        or args.rpc_timeout <= 0
        or args.connect_retries < 0
    ):
        parser.error(
            "require finite positive timings, with nonnegative warmup and retries"
        )
    for value, ceiling in (
        (args.transaction_bytes, 64 * MIB),
        (args.group_bytes, 128 * MIB),
    ):
        if value is not None and not 1 <= value <= ceiling:
            parser.error(f"specified byte cap must be between 1 and {ceiling}")
    if args.sync_tracer:
        args.sync_tracer = args.sync_tracer.resolve()
        if platform.system() != "Linux" or not args.sync_tracer.is_file():
            parser.error("--sync-tracer requires a Linux shared library")
    return args


class Distribution:
    """Accumulate 0.01 ms buckets, without retaining individual requests."""

    def __init__(self):
        self.buckets = Counter()

    def add(self, milliseconds):
        self.buckets[round(milliseconds * 100)] += 1

    def summary(self):
        return weighted_summary(self.buckets, divisor=100)


def weighted_summary(buckets, divisor=1):
    if not buckets:
        return None
    count = sum(buckets.values())
    thresholds = iter(
        (
            ("p50", math.ceil(count * 0.50)),
            ("p95", math.ceil(count * 0.95)),
            ("p99", math.ceil(count * 0.99)),
        )
    )
    threshold = next(thresholds, None)
    summary = dict(
        count=count,
        min=min(buckets) / divisor,
        max=max(buckets) / divisor,
        mean=sum(value * n for value, n in buckets.items()) / count / divisor,
    )
    seen = 0
    for value, n in sorted(buckets.items()):
        seen += n
        while threshold and seen >= threshold[1]:
            summary[threshold[0]] = value / divisor
            threshold = next(thresholds, None)
    return summary


class Rpc(scale.RpcClient):
    """Use the normal wire framing without production_scale's per-RPC log."""

    async def exchange(self, method, parameters, *, deadline=None, on_send=None):
        clock = asyncio.get_running_loop().time
        self.request_number += 1
        request_id = str(self.request_number)
        payload = json.dumps(
            dict(
                jsonrpc="2.0",
                workgraph_api="0.7",
                id=request_id,
                method=method,
                params=parameters,
            ),
            separators=(",", ":"),
        ).encode()
        sample = scale.Sample(method, None, None, request_id, None, 0)
        writer = None
        connected_at = clock()
        try:
            async with asyncio.timeout(self.timeout):
                reader, writer = await self.connect(sample, self.connect_retries)
                sent = clock()
                if deadline is not None and sent >= deadline:
                    return None
                if on_send:
                    on_send(sent)
                writer.write(scale.FRAME_HEADER.pack(len(payload)) + payload)
                await writer.drain()
                (size,) = scale.FRAME_HEADER.unpack(await reader.readexactly(4))
                if not 0 < size <= scale.FRAME_LIMIT:
                    raise ValueError(f"{method}: invalid reply length {size}")
                raw = await reader.readexactly(size)
                finished = clock()
                response = json.loads(raw)
                if (
                    response.get("id") != request_id
                    or response.get("jsonrpc") != "2.0"
                    or ("error" in response) == ("result" in response)
                ):
                    raise ValueError(f"{method}: invalid response envelope")
                return SimpleNamespace(
                    result=response.get("result"),
                    error=response.get("error"),
                    sent=sent,
                    end=finished,
                    elapsed_ms=(finished - sent) * 1000,
                    connect_ms=(sent - connected_at) * 1000,
                    retries=sample.connect_attempts - 1,
                )
        finally:
            if writer:
                writer.close()


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def rejected_at_admission(response):
    error = response.error
    return error.get("data", {}).get(
        "kind"
    ) == "Blocked" and "request not admitted:" in json.dumps(error)


@dataclass
class Epoch:
    name: str
    path: Path
    baseline: int
    receipts: Path
    issued: int = 0
    accepted: int = 0
    final_revision: int = 0


class Traffic:
    def __init__(self, start, seconds, observation_interval):
        self.start = start
        self.stop = start + seconds
        self.observation_interval = observation_interval
        self.observation_slots = math.ceil(
            math.nextafter(seconds / observation_interval, 0)
        )
        self.counts = Counter()
        self.write_ms = Distribution()
        self.connect_ms = Distribution()
        self.ack_window_ms = Distribution()
        self.peak = self.in_flight = 0
        self.last_write_reply = start
        self.observers = {
            method: dict(
                counts=Counter(),
                next_slot=0,
                elapsed=Distribution(),
                scheduled=Distribution(),
            )
            for method in ("ticket.context", "changes.read")
        }

    def phase(self, instant):
        if instant < self.start:
            return "warmup"
        return "window" if instant < self.stop else "drain"

    def sent(self, instant):
        self.counts[f"issued_{self.phase(instant)}"] += 1
        self.in_flight += 1
        self.peak = max(self.peak, self.in_flight)

    def completed(self, reply, accepted):
        self.in_flight -= 1
        self.last_write_reply = max(self.last_write_reply, reply.end)
        phase = self.phase(reply.end)
        status = "completed" if accepted else "refused"
        self.counts[f"{status}_{phase}"] += 1
        if accepted and phase == "window":
            self.ack_window_ms.add(reply.elapsed_ms)
        if self.phase(reply.sent) == "window":
            self.connect_ms.add(reply.connect_ms)
            self.counts["window_connection_retries"] += reply.retries
            if accepted:
                self.write_ms.add(reply.elapsed_ms)

    def summary(self):
        counts = {
            f"{kind}_{phase}": self.counts[f"{kind}_{phase}"]
            for kind in ("issued", "completed", "refused")
            for phase in ("warmup", "window", "drain")
        }
        return dict(
            **counts,
            window_connection_retries=self.counts["window_connection_retries"],
            peak_writes_in_flight=self.peak,
            durable_writes_per_second=self.counts["completed_window"]
            / (self.stop - self.start),
            window_sent_write_rpc_ms=self.write_ms.summary(),
            window_ack_write_rpc_ms=self.ack_window_ms.summary(),
            window_sent_write_connect_ms=self.connect_ms.summary(),
            observers={
                method: dict(
                    counts=dict(
                        stats["counts"],
                        scheduled=self.observation_slots,
                        skipped=self.observation_slots - stats["counts"]["issued"],
                    ),
                    rpc_ms=stats["elapsed"].summary(),
                    scheduled_to_reply_ms=stats["scheduled"].summary(),
                )
                for method, stats in self.observers.items()
            },
        )


async def observe(rpc, epoch, traffic, method, finished):
    clock = asyncio.get_running_loop().time
    stats = traffic.observers[method]
    interval = traffic.observation_interval
    after = epoch.baseline
    last_revision = epoch.baseline
    while not finished.is_set():
        slot = max(stats["next_slot"], math.floor((clock() - traffic.start) / interval))
        if slot >= traffic.observation_slots:
            return
        due = traffic.start + slot * interval
        try:
            await asyncio.wait_for(finished.wait(), max(0, due - clock()))
            return
        except TimeoutError:
            if finished.is_set():
                return
        parameters = dict(workspace_id=epoch.name, limit="1")
        if method == "ticket.context":
            parameters.update(ticket_id="observer")
        else:
            parameters.update(after=str(after), source="planning")
        reply = await rpc.exchange(method, parameters, deadline=traffic.stop)
        if reply is None:
            break
        stats["next_slot"] = slot + 1
        stats["counts"]["issued"] += 1
        if reply.error:
            if not rejected_at_admission(reply):
                raise scale.Rejected(reply.error)
            stats["counts"]["refused"] += 1
        else:
            revision = int(reply.result["meta"]["workspace_revision"])
            require(revision >= last_revision, f"{method}: revision regressed")
            last_revision = revision
            if method == "changes.read":
                # Probe one page after the last captured head, even if prior pages
                # held more than one change. This observer measures read access.
                after = revision
            stats["counts"]["completed"] += 1
            stats["counts"][f"completed_{traffic.phase(reply.end)}"] += 1
            stats["elapsed"].add(reply.elapsed_ms)
            stats["scheduled"].add((reply.end - due) * 1000)


async def saturate(args, rpc, epoch, traffic, clients, epoch_limit):
    clock = asyncio.get_running_loop().time
    # One uint32 per attempted write, flushed at the epoch boundary. A zero is
    # an unsent or refused write; positive entries bind revision, actor, phase.
    receipts = array("I", [0]) * epoch_limit
    body = "x" * args.comment_bytes
    finished = asyncio.Event()

    async def writer(client):
        actor = f"writer-{client}"
        while epoch.issued < epoch_limit and clock() < traffic.stop:
            index = epoch.issued
            epoch.issued += 1
            comment_id = f"note-{index}"
            reply = await rpc.exchange(
                "comment.add",
                dict(
                    workspace_id=epoch.name,
                    actor_id=actor,
                    mutation_id=comment_id,
                    comment_id=comment_id,
                    body=body,
                    target=dict(kind="ticket", id=f"t-{index % args.targets:04}"),
                ),
                deadline=traffic.stop,
                on_send=traffic.sent,
            )
            if reply is None:
                return
            if reply.error:
                traffic.completed(reply, False)
                if not rejected_at_admission(reply):
                    raise scale.Rejected(reply.error)
                # Prevent an admission rejection from turning into a tight retry loop.
                await asyncio.sleep(0.001)
                continue
            traffic.completed(reply, True)
            revision = int(reply.result["meta"]["workspace_revision"])
            delta = revision - epoch.baseline
            require(
                reply.result["meta"]["durable"] is True
                and reply.result["data"]["comment_id"] == comment_id
                and 1 <= delta <= epoch_limit,
                "invalid durable write receipt",
            )
            receipts[index] = (
                delta * ACTOR_STRIDE
                + client
                + (PHASE_FLAG if traffic.phase(reply.sent) == "window" else 0)
            )
            epoch.accepted += 1

    async def writers():
        try:
            async with asyncio.TaskGroup() as tasks:
                for client in range(clients):
                    tasks.create_task(writer(client))
        finally:
            finished.set()

    async with asyncio.TaskGroup() as tasks:
        tasks.create_task(writers())
        for method in traffic.observers:
            tasks.create_task(observe(rpc, epoch, traffic, method, finished))

    with epoch.receipts.open("wb") as file:
        receipts[: epoch.issued].tofile(file)
    view = await rpc.call("workspace.get", {"workspace_id": epoch.name}, record=False)
    epoch.final_revision = int(view["meta"]["workspace_revision"])
    require(
        epoch.final_revision == epoch.baseline + epoch.accepted,
        f"{epoch.name}: final revision does not equal baseline plus durable replies",
    )


def exact(file, size):
    data = file.read(size)
    require(len(data) == size, f"{file.name}: truncated journal frame")
    return data


def scan_frames(path, transaction):
    """Read at most one transaction and a small fixed blob chunk at a time."""
    with path.open("rb") as file:
        while header := file.read(HEADER.size):
            require(len(header) == HEADER.size, f"{path}: truncated frame header")
            magic, length, complement, digest = HEADER.unpack(header)
            require(
                magic == b"WGSEG001"
                and length ^ complement == 0xFFFFFFFF
                and 4 <= length <= 256 * MIB,
                f"{path}: bad frame header",
            )
            frame_hash = hashlib.sha256()
            remaining = length

            def body(size):
                nonlocal remaining
                require(size <= remaining, f"{path}: entry exceeds frame")
                remaining -= size
                chunk = exact(file, size)
                frame_hash.update(chunk)
                return chunk

            (count,) = scale.FRAME_HEADER.unpack(body(4))
            members = measured = 0
            for _ in range(count):
                kind, expected, size = ENTRY.unpack(body(ENTRY.size))
                if kind == 1:
                    require(0 < size <= 4 * MIB, f"{path}: invalid transaction size")
                    raw = body(size)
                    require(
                        hashlib.sha256(raw).digest() == expected,
                        f"{path}: bad transaction checksum",
                    )
                    is_write, in_window = transaction(json.loads(raw), expected.hex())
                    members += is_write
                    measured += in_window
                else:
                    require(kind == 2, f"{path}: invalid entry kind")
                    blob_hash = hashlib.sha256()
                    while size:
                        chunk = min(size, 256 * 1024)
                        blob_hash.update(body(chunk))
                        size -= chunk
                    require(
                        blob_hash.digest() == expected, f"{path}: bad blob checksum"
                    )
            require(
                remaining == 0
                and frame_hash.digest() == digest
                and exact(file, 8) == b"WGEND001",
                f"{path}: bad frame checksum or footer",
            )
            yield members, measured, length + HEADER.size + 8


def verify_journal(epochs, group_limit):
    groups, window_groups, frame_bytes = Counter(), Counter(), Counter()
    mixed_frames = 0
    for epoch in epochs:
        sequence, previous = 0, None
        receipts = array("I")
        with epoch.receipts.open("rb") as file:
            receipts.fromfile(file, epoch.issued)

        def transaction(tx, digest):
            nonlocal sequence, previous
            sequence += 1
            require(
                tx["workspace_id"] == epoch.name
                and int(tx["sequence"]) == sequence
                and tx["previous"] == previous
                and tx["response"]["durable"] is True
                and int(tx["response"]["workspace_revision"]) == sequence,
                f"{epoch.name}: invalid transaction at revision {sequence}",
            )
            previous = digest
            if sequence <= epoch.baseline:
                return False, False
            actor, separator, mutation = tx["key"].partition(":")
            require(
                separator
                and actor.startswith("writer-")
                and mutation.startswith("note-"),
                f"{epoch.name}: unexpected mutation {tx['key']}",
            )
            index = int(mutation.removeprefix("note-"))
            client = int(actor.removeprefix("writer-"))
            require(
                0 <= index < len(receipts) and 0 <= client < ACTOR_STRIDE,
                f"{epoch.name}: invalid writer or mutation id",
            )
            expected = receipts[index]
            receipt = (sequence - epoch.baseline) * ACTOR_STRIDE + client
            require(
                expected & ~PHASE_FLAG == receipt,
                f"{epoch.name}: receipt differs from journal",
            )
            receipts[index] = 0
            return True, bool(expected & PHASE_FLAG)

        base = epoch.path / f"{JOURNAL_PREFIX}.wgs"
        if base.exists():
            for members, measured, size in scan_frames(base, transaction):
                if members:
                    require(
                        members <= group_limit,
                        f"{epoch.name}: group exceeds configured limit",
                    )
                    groups[members] += 1
                    frame_bytes[size] += 1
                if measured == members and members:
                    window_groups[members] += 1
                elif measured:
                    mixed_frames += 1

        require(
            sequence == epoch.final_revision and not any(receipts),
            f"{epoch.name}: journal does not cover the full acknowledged revision span",
        )
    return dict(
        planning_frames=sum(groups.values()),
        exact_group_limit_frames=groups[group_limit],
        group_size_histogram=groups,
        window_sent_only_group_size_histogram=window_groups,
        window_sent_mixed_frames=mixed_frames,
        write_frame_bytes=weighted_summary(frame_bytes),
        total_write_frame_bytes=sum(size * n for size, n in frame_bytes.items()),
    )


def cpu_seconds(pid):
    proc = Path(f"/proc/{pid}/stat")
    if not proc.exists():
        return None
    fields = proc.read_text().rsplit(")", 1)[1].split()
    return (int(fields[11]) + int(fields[12])) / os.sysconf("SC_CLK_TCK")


def trace_summary(path, start, stop):
    journal_ns = total_ns = 0
    journal_calls = total_calls = 0
    start_ns = round(start * 1e9)
    stop_ns = round(stop * 1e9)
    if path.exists():
        with path.open() as file:
            for line in file:
                fields = line.rstrip("\n").split("\t", 2)
                require(
                    len(fields) == 3,
                    "recompile the current bench/planning_sync_trace.c",
                )
                duration, call_start, name = fields
                call_start = int(call_start)
                duration = min(stop_ns, call_start + int(duration)) - max(
                    start_ns, call_start
                )
                if duration <= 0:
                    continue
                total_calls += 1
                total_ns += duration
                if Path(name).name.startswith(f"{JOURNAL_PREFIX}") and name.endswith(
                    ".wgs"
                ):
                    journal_calls += 1
                    journal_ns += duration
    return dict(
        journal_syncs=journal_calls,
        all_syncs=total_calls,
        journal_fsync_ms=journal_ns / 1e6,
        all_fsync_ms=total_ns / 1e6,
        journal_fsync_ms_per_elapsed_ms=journal_ns / (stop_ns - start_ns),
    )


async def ready(args, rpc, process):
    clock = asyncio.get_running_loop().time
    deadline = clock() + args.rpc_timeout
    while clock() < deadline:
        require(process.poll() is None, "daemon exited at startup; see daemon.log")
        try:
            await rpc.call("initialize", record=False, timeout=1)
            return
        except (FileNotFoundError, ConnectionRefusedError):
            await asyncio.sleep(0.01)
    raise TimeoutError("daemon readiness timed out")


async def stop(rpc, process):
    if process.poll() is not None:
        return
    try:
        await rpc.call("daemon.shutdown", record=False, timeout=5)
        await asyncio.to_thread(process.wait, 10)
    finally:
        if process.poll() is None:
            process.kill()
            await asyncio.to_thread(process.wait)
    require(process.returncode == 0, f"daemon exited with {process.returncode}")


async def run_case(args, group_limit, clients, folder):
    clock = asyncio.get_running_loop().time
    with (
        tempfile.TemporaryDirectory(prefix="wg-cap-", dir="/tmp") as sockdir,
        tempfile.TemporaryDirectory(prefix="workspaces-", dir=folder) as datadir,
        (folder / "daemon.log").open("w") as log,
    ):
        data = Path(datadir)
        address = str(Path(sockdir) / "s")
        rpc = Rpc(
            address, args.rpc_timeout, args.connect_retries, None, "planning-capacity"
        )
        command = [
            str(args.exe),
            "serve",
            str(data / "registry"),
            address,
            "--group-planning-writes",
            "--planning-group-max-writes",
            str(group_limit),
        ]
        for flag, limit in (
            ("--planning-group-max-transaction-bytes", args.transaction_bytes),
            ("--planning-group-max-bytes", args.group_bytes),
        ):
            if limit is not None:
                command.extend([flag, str(limit)])
        arm, trace = data / "armed", folder / "sync.tsv"
        env = os.environ.copy()
        if args.sync_tracer:
            env.update(
                LD_PRELOAD=str(args.sync_tracer),
                EIO_BACKEND="posix",
                WG_SYNC_TRACE=str(trace),
                WG_SYNC_ARM=str(arm),
                WG_SYNC_TIMESTAMPS="1",
            )
        process = subprocess.Popen(command, env=env, stdout=log, stderr=log)
        epochs = []
        active_traffic_seconds = 0
        rollovers_seconds = 0
        cpu = {}
        # Keep large padded comments away from the 512 MiB transaction retention cap.
        epoch_limit = min(
            args.epoch_writes, (400 * MIB) // (2 * args.comment_bytes + 4096)
        )
        try:
            await ready(args, rpc, process)
            targets = [scale.seed_ticket(i) for i in range(args.targets)]
            targets.append(
                dict(
                    method="ticket.create",
                    params=dict(ticket_id="observer", title="Independent observer"),
                )
            )

            async def seed_epoch():
                name = f"epoch-{len(epochs):05}"
                # scale.seed records setup calls only, directed away from measured traffic.
                setup = scale.RpcClient(
                    address, args.rpc_timeout, 0, SimpleNamespace(requests=log), "seed"
                )
                await scale.seed(setup, SimpleNamespace(root=data), name, targets)
                view = await rpc.call(
                    "workspace.get", {"workspace_id": name}, record=False
                )
                epoch = Epoch(
                    name,
                    data / name,
                    int(view["meta"]["workspace_revision"]),
                    data / f"{name}.receipts",
                )
                epochs.append(epoch)
                return epoch

            initial = await seed_epoch()
            started = clock() + args.warmup
            traffic = Traffic(started, args.seconds, args.observe_every)

            def boundary(label):
                cpu[label] = (clock(), time.process_time(), cpu_seconds(process.pid))
                if args.sync_tracer:
                    if label == "start":
                        arm.touch()
                    else:
                        arm.unlink(missing_ok=True)

            start_timer = asyncio.get_running_loop().call_at(
                traffic.start, boundary, "start"
            )
            stop_timer = asyncio.get_running_loop().call_at(
                traffic.stop, boundary, "stop"
            )
            epoch, finished = initial, clock()
            try:
                while True:
                    began = clock()
                    await saturate(args, rpc, epoch, traffic, clients, epoch_limit)
                    finished = clock()
                    active_traffic_seconds += max(
                        0, min(finished, traffic.stop) - max(began, traffic.start)
                    )
                    await rpc.call(
                        "workspace.close",
                        dict(
                            workspace_id=epoch.name,
                            actor_id="bench-admin",
                            mutation_id=f"close-{epoch.name}",
                        ),
                        record=False,
                    )
                    if clock() >= traffic.stop:
                        break
                    epoch = await seed_epoch()
                    rollovers_seconds += max(
                        0, min(clock(), traffic.stop) - max(finished, traffic.start)
                    )
            finally:
                start_timer.cancel()
                stop_timer.cancel()
                arm.unlink(missing_ok=True)
            drain = max(0, traffic.last_write_reply - traffic.stop)
        finally:
            await stop(rpc, process)

        journal = verify_journal(epochs, group_limit)
        measured_cpu = None
        if "start" in cpu and "stop" in cpu:
            (
                (start_wall, start_client, start_daemon),
                (end_wall, end_client, end_daemon),
            ) = (cpu["start"], cpu["stop"])
            elapsed = end_wall - start_wall
            measured_cpu = dict(
                sampled_wall_seconds=elapsed,
                client_cores=(end_client - start_client) / elapsed,
                daemon_cores=(
                    (end_daemon - start_daemon) / elapsed
                    if start_daemon is not None
                    else None
                ),
            )
        return dict(
            event="planning_group_capacity",
            group_limit=group_limit,
            clients=clients,
            seconds=args.seconds,
            warmup_seconds=args.warmup,
            drain_seconds=drain,
            epoch_write_limit=epoch_limit,
            epochs=len(epochs),
            rollover_seconds=rollovers_seconds,
            traffic_active_window_seconds=active_traffic_seconds,
            comment_bytes=args.comment_bytes,
            targets=args.targets,
            transaction_bytes=args.transaction_bytes or 4 * MIB,
            group_bytes=args.group_bytes or 32 * MIB,
            window_cpu=measured_cpu,
            sync_trace=(
                trace_summary(trace, traffic.start, traffic.stop)
                if args.sync_tracer
                else None
            ),
            verified_revisions=[
                dict(
                    workspace=e.name,
                    baseline=e.baseline,
                    final=e.final_revision,
                    issued_slots=e.issued,
                    durable=e.accepted,
                )
                for e in epochs
            ],
            **traffic.summary(),
            **journal,
        )


def main():
    args = options()
    need = max(CONNECTION_CEILING, max(args.clients)) + 128
    soft, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
    if soft < need:
        require(
            hard == resource.RLIM_INFINITY or hard >= need,
            f"file descriptor hard limit {hard} is below {need}",
        )
        resource.setrlimit(resource.RLIMIT_NOFILE, (need, hard))
    args.root.mkdir(parents=True, exist_ok=False)
    host = dict(
        platform=platform.platform(),
        machine=platform.machine(),
        cpu_count=os.cpu_count(),
        python=platform.python_version(),
        executable_version=subprocess.check_output(
            [str(args.exe), "--version"], text=True
        ).strip(),
        eio_backend=("posix" if args.sync_tracer else os.environ.get("EIO_BACKEND")),
        **scale.hardware(),
    )
    with (args.root / "results.jsonl").open("w", buffering=1) as output:
        for group_limit in args.group_limits:
            for clients in args.clients:
                folder = args.root / f"group-{group_limit}-clients-{clients}"
                folder.mkdir()
                try:
                    result = asyncio.run(run_case(args, group_limit, clients, folder))
                except Exception as exc:
                    result = dict(
                        event="planning_group_capacity_failed",
                        group_limit=group_limit,
                        clients=clients,
                        error=repr(exc),
                    )
                    print(
                        json.dumps(dict(result, host=host), sort_keys=True), file=output
                    )
                    raise
                encoded = json.dumps(dict(result, host=host), sort_keys=True)
                print(encoded, file=output)
                print(encoded, flush=True)


if __name__ == "__main__":
    main()
