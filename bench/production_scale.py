"""Measure a Workgraph executable using fresh, isolated durable workspaces.

Run with Python 3.11+:
    python3 bench/production_scale.py EXECUTABLE NEW_ABSOLUTE_DIRECTORY

Per-request samples and summaries are written as JSON Lines. Fixture directories
and daemon logs remain available. The measured requests use individual RPCs.
Optional retries cover transient connect failures before any request bytes
are sent. See --help for workload dimensions.
"""

import argparse
import asyncio
from collections import Counter
from dataclasses import dataclass, field
import errno
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import platform
import statistics
import struct
import subprocess
import tempfile
import time

import production_scale_pool as pool


FRAME_HEADER = struct.Struct(">I")
FRAME_LIMIT = 4 * 1024 * 1024
SEED_BATCH_OPERATIONS = 32
TRANSIENT_CONNECT_ERRORS = {errno.EAGAIN, errno.ECONNABORTED, errno.ECONNREFUSED, errno.ENOBUFS}
LOAD_FIELDS = (
    "connections", "parked_observers", "reserved_frame_bytes", "queued_operations",
    "oldest_queue_ms", "executing", "accepted_connections", "refused_requests",
)


def options():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path)
    parser.add_argument("directory", type=Path, help="Fresh absolute output directory.")
    parser.add_argument("--scenario", choices=["all", "parked", "fanout", "hot", "spread", "pooled",
                                               "reads", "writes", "mixed"],
                        default="all")
    parser.add_argument("--clients", type=int, default=256, help="Concurrent active agents.")
    parser.add_argument("--tickets", type=int, default=500, help="Aggregate planning tickets.")
    parser.add_argument("--shards", type=int, default=8, help="Workspaces in spread scenario.")
    parser.add_argument("--rounds", type=int, default=2, help="Context/progress pairs per agent.")
    parser.add_argument("--work-ms", type=int, default=0,
                        help="Mean non-RPC work time per round with deterministic 50–150%% jitter.")
    parser.add_argument("--arrival-window-ms", type=int, default=0,
                        help="Spread agent starts evenly over this window in hot, spread and pooled "
                             "workflows. Zero starts all agents together.")
    parser.add_argument("--fixture-comments", type=int, default=2, help="Preseeded comments per ticket.")
    parser.add_argument("--fanout", type=int, default=256)
    parser.add_argument("--wait-counts", type=int, nargs="+", default=[0, 63, 64, 80])
    parser.add_argument("--wait-ms", type=int, default=3000, help="Parked server wait deadline.")
    parser.add_argument("--wait-settle-ms", type=int, default=150)
    parser.add_argument("--rpc-timeout", type=float, default=60, help="Seconds per client RPC.")
    parser.add_argument("--connect-retries", type=int, default=0,
                        help="Transient connect retries per RPC with bounded backoff and jitter.")
    parser.add_argument("--group-planning-writes", action="store_true",
                        help="Benchmark grouped publication (default comparison arm uses individual syncs).")
    args = parser.parse_args()
    if not args.directory.is_absolute():
        parser.error("output directory must be absolute")
    if not (1 <= args.clients <= args.tickets <= 10000 and 1 <= args.shards <= 10000):
        parser.error("clients must fit the ticket population, with counts from 1 to 10000")
    if args.scenario in ("spread", "all") and args.shards > args.clients:
        parser.error("spread requires at least one client per shard")
    if args.scenario == "pooled" and args.tickets < max(pool.POOL_TICKETS,
                                                       args.clients + pool.POOL_TICKETS - pool.POOL_LIMIT):
        parser.error("pooled requires 50 tickets and enough unpooled or pool-admissible work for all clients")
    if args.rounds < 1 or args.fixture_comments < 0 or not 1 <= args.fanout <= 9999:
        parser.error("rounds and fanout must be positive and fixture-comments nonnegative")
    if args.work_ms < 0 or args.connect_retries < 0:
        parser.error("work-ms and connect-retries must be nonnegative")
    if args.arrival_window_ms < 0 or (args.arrival_window_ms and args.scenario not in
                                      ("all", "hot", "spread", "pooled")):
        parser.error("arrival-window-ms requires a nonnegative window for an agent workflow")
    if not (0 < args.wait_settle_ms < args.wait_ms <= 25000
            and math.isfinite(args.rpc_timeout) and args.rpc_timeout > args.wait_ms / 1000
            and all(count >= 0 for count in args.wait_counts)):
        parser.error("require 0 < wait-settle-ms < wait-ms <= 25000, wait-counts >= 0, "
                     "and rpc-timeout greater than wait-ms")
    return args


class Report:
    def __init__(self, measurements, requests, daemon_load):
        self.measurements = measurements
        self.requests = requests
        self.daemon_load = daemon_load

    def emit(self, event, **fields):
        line = json.dumps(dict(event=event, **fields), sort_keys=True)
        print(line, flush=True)
        self.measurements.write(line + "\n")
        self.measurements.flush()


def milliseconds(started, *, until=None):
    return ((time.perf_counter() if until is None else until) - started) * 1000


def distribution(values):
    ordered = sorted(values)
    if not ordered:
        return None

    def percentile(fraction):
        return ordered[math.ceil(len(ordered) * fraction) - 1]

    return dict(count=len(ordered), min=ordered[0], mean=statistics.mean(ordered), p50=percentile(.50),
                p95=percentile(.95), p99=percentile(.99), max=ordered[-1])


class Rejected(Exception):
    def __init__(self, error):
        super().__init__(json.dumps(error, sort_keys=True))
        detail = error.get("data")
        self.kind = detail.get("kind", "rpc_error") if isinstance(detail, dict) else "rpc_error"


@dataclass
class Sample:
    method: str
    workspace: str | None
    actor: str | None
    request_id: str
    mutation_id: str | None
    started_ms: float
    connect_attempts: int = 0
    connect_retry_errors: dict[str, int] = field(default_factory=dict)
    connect_retry_sleep_ms: float = 0
    send_ms: float | None = None
    connect_ms: float | None = None
    elapsed_ms: float | None = None
    response_bytes: int | None = None
    status: str = "ok"
    error: str | None = None


class RpcClient:
    def __init__(self, address, timeout, connect_retries, report, scenario):
        self.address = address
        self.timeout = timeout
        self.connect_retries = connect_retries
        self.report = report
        self.scenario = scenario
        self.samples = []
        self.epoch = time.perf_counter()
        self.request_number = 0

    async def connect(self, sample, retries):
        for attempt in range(retries + 1):
            sample.connect_attempts += 1
            try:
                return await asyncio.open_unix_connection(self.address)
            except OSError as exc:
                if attempt >= retries or exc.errno not in TRANSIENT_CONNECT_ERRORS:
                    raise
                reason = errno.errorcode[exc.errno]
                sample.connect_retry_errors[reason] = sample.connect_retry_errors.get(reason, 0) + 1
                jitter = 0.75 + ((int(sample.request_id) * 19 + attempt * 67) % 101) / 200
                delay = .025 * (2 ** min(attempt, 5)) * jitter
                sleep_started = time.perf_counter()
                await asyncio.sleep(delay)
                sample.connect_retry_sleep_ms += milliseconds(sleep_started)
        raise RuntimeError("connection retry loop must connect or raise")

    async def call(self, method, params=None, *, record=True, timeout=None):
        started = time.perf_counter()
        params = {} if params is None else params
        self.request_number += 1
        request_id = str(self.request_number)
        payload = json.dumps(dict(jsonrpc="2.0", workgraph_api="0.7", id=request_id,
                                  method=method, params=params),
                             separators=(",", ":")).encode()
        if not 0 < len(payload) <= FRAME_LIMIT:
            raise ValueError(f"{method}: invalid outbound frame length {len(payload)}")
        sample = Sample(method, params.get("workspace_id"), params.get("actor_id"), request_id,
                        params.get("mutation_id"), milliseconds(self.epoch, until=started))
        writer = None
        try:
            async def exchange():
                nonlocal writer
                reader, writer = await self.connect(sample, self.connect_retries if record else 0)
                sample.connect_ms = milliseconds(started)
                writer.write(FRAME_HEADER.pack(len(payload)) + payload)
                await writer.drain()
                sample.send_ms = milliseconds(started)
                size, = FRAME_HEADER.unpack(await reader.readexactly(FRAME_HEADER.size))
                if not 0 < size <= FRAME_LIMIT:
                    raise ValueError(f"{method}: invalid inbound frame length {size}")
                body = await reader.readexactly(size)
                sample.response_bytes = len(body)
                response = json.loads(body)
                if (response.get("jsonrpc") != "2.0" or response.get("id") != request_id
                        or ("error" in response) == ("result" in response)):
                    raise ValueError(f"{method}: unexpected response envelope {response!r}")
                if "error" in response:
                    raise Rejected(response["error"])
                return response["result"]

            return await asyncio.wait_for(exchange(), self.timeout if timeout is None else timeout)
        except Rejected as exc:
            sample.status = "rejected"
            sample.error = exc.kind
            raise
        except TimeoutError:
            sample.status = "timeout"
            sample.error = "deadline"
            raise
        except (OSError, asyncio.IncompleteReadError) as exc:
            sample.status = "transport_error"
            sample.error = f"{type(exc).__name__}: {exc}"
            raise
        except asyncio.CancelledError:
            sample.status = "canceled"
            raise
        except (ValueError, TypeError, AttributeError) as exc:
            sample.status = "protocol_error"
            sample.error = f"{type(exc).__name__}: {exc}"
            raise
        finally:
            sample.elapsed_ms = milliseconds(started)
            if record:
                self.samples.append(sample)
                self.report.requests.write(json.dumps(dict(scenario=self.scenario, **vars(sample)),
                                                       sort_keys=True) + "\n")
            if writer is not None:
                writer.close()

    async def mutate(self, method, workspace, key, *, actor="bench-admin", **parameters):
        return await self.call(method, dict(workspace_id=workspace, actor_id=actor,
                                            mutation_id=key, **parameters))


def summarize(samples):
    accepted = [sample for sample in samples if sample.status == "ok"]
    retry_errors = Counter()
    for sample in samples:
        retry_errors.update(sample.connect_retry_errors)
    return dict(offered=len(samples), successes=len(accepted), failures_count=len(samples) - len(accepted),
                statuses=dict(Counter(s.status for s in samples)),
                failures=dict(Counter(s.error for s in samples if s.error)),
                connect_attempts=sum(s.connect_attempts for s in samples),
                connect_retries=sum(retry_errors.values()), connect_retry_errors=dict(retry_errors),
                recovered_after_connect_retry=sum(bool(s.connect_retry_errors) for s in accepted),
                elapsed_ms=distribution([s.elapsed_ms for s in accepted]),
                connect_ms=distribution([s.connect_ms for s in accepted]),
                after_send_ms=distribution([s.elapsed_ms - s.send_ms for s in accepted]))


def peak_in_flight(samples):
    boundaries = [(s.started_ms, 1) for s in samples]
    boundaries.extend((s.started_ms + s.elapsed_ms, -1) for s in samples)
    peak = current = 0
    for _, delta in sorted(boundaries):
        current += delta
        peak = max(peak, current)
    return peak


def hardware_value(key):
    proc = subprocess.run(["sysctl", "-n", key], text=True, capture_output=True)
    return proc.stdout.strip() if proc.returncode == 0 else None


def hardware():
    if platform.system() == "Darwin":
        return dict(model=hardware_value("hw.model"), processor=hardware_value("machdep.cpu.brand_string"),
                    memory_bytes=int(hardware_value("hw.memsize")))
    memory_file = Path("/proc/meminfo")
    if memory_file.exists():
        mem_line = memory_file.read_text().splitlines()[0]
        memory_bytes = int(mem_line.split()[1]) * 1024
    else:
        memory_bytes = None
    return dict(processor=platform.processor(), memory_bytes=memory_bytes)


class Daemon:
    def __init__(self, args, rpc, root, log, *, group_planning_writes=False, search_workers=None, history_durability="durable"):
        self.args = args
        self.rpc = rpc
        self.root = root
        self.log = log
        self.history_durability = history_durability
        self.search_workers = search_workers
        self.group_planning_writes = group_planning_writes
        self.process = None

    async def start(self):
        began = time.perf_counter()
        command = [str(self.args.executable), "serve", str(self.root / "registry"), self.rpc.address]
        command.extend(["--history-durability", self.history_durability])
        if self.search_workers is not None:
            command.extend(["--search-workers", str(self.search_workers)])
        command.append("--group-planning-writes" if self.group_planning_writes
                       else "--individual-planning-writes")
        self.process = subprocess.Popen(
            command,
            stdout=self.log, stderr=self.log,
        )
        while milliseconds(began) < self.args.rpc_timeout * 1000:
            if self.process.poll() is not None:
                raise RuntimeError(f"daemon exited at startup; see {self.log.name}")
            try:
                await self.rpc.call("initialize", record=False, timeout=1)
                return began, milliseconds(began)
            except (FileNotFoundError, ConnectionRefusedError):
                await asyncio.sleep(.01)
        raise TimeoutError(f"daemon readiness timed out; see {self.log.name}")

    async def stop(self):
        if self.process is None:
            return
        try:
            if self.process.poll() is None:
                await self.rpc.call("daemon.shutdown", timeout=5)
                await asyncio.to_thread(self.process.wait, 10)
        finally:
            if self.process.poll() is None:
                self.process.terminate()
                try:
                    await asyncio.to_thread(self.process.wait, 10)
                except subprocess.TimeoutExpired:
                    self.process.kill()
                    await asyncio.to_thread(self.process.wait)

    def rss_bytes(self):
        proc = subprocess.run(["ps", "-o", "rss=", "-p", str(self.process.pid)],
                              text=True, capture_output=True)
        if proc.returncode == 0 and proc.stdout.strip():
            return int(proc.stdout.strip()) * 1024
        return 0

    async def sample_rss(self, values, finished):
        while not finished.is_set():
            current = await asyncio.to_thread(self.rss_bytes)
            if current:
                values.append(current)
            try:
                await asyncio.wait_for(finished.wait(), .10)
            except TimeoutError:
                pass


class LoadSampler:
    def __init__(self, rpc, enabled, phase):
        self.rpc = RpcClient(rpc.address, rpc.timeout, 0, rpc.report, rpc.scenario)
        self.enabled = enabled
        self.phase = phase
        self.samples = []
        self.errors = Counter()

    async def read(self):
        began = time.perf_counter()
        record = dict(scenario=self.rpc.scenario, phase=self.phase,
                      started_ms=milliseconds(self.rpc.epoch, until=began))
        try:
            response = await self.rpc.call("daemon.load", record=False, timeout=.5)
            fields = {name: int(response["data"][name]) for name in LOAD_FIELDS}
            self.samples.append(fields)
            record.update(counters=fields)
        except (Rejected, OSError, asyncio.IncompleteReadError) as exc:
            reason = exc.kind if isinstance(exc, Rejected) else type(exc).__name__
            self.errors[reason] += 1
            record.update(error=reason)
        self.rpc.report.daemon_load.write(json.dumps(record, sort_keys=True) + "\n")

    async def run(self, finished):
        if self.enabled:
            while not finished.is_set():
                await self.read()
                try:
                    await asyncio.wait_for(finished.wait(), .1)
                except TimeoutError:
                    pass
            await self.read()

    def summary(self):
        return dict(available=self.enabled, sample_count=len(self.samples), errors=dict(self.errors),
                    sampled_high_water={key: max(s[key] for s in self.samples) for key in LOAD_FIELDS}
                    if self.samples else None)


def spread(number, workspaces):
    quotient, extra = divmod(number, workspaces)
    return [quotient + (index < extra) for index in range(workspaces)]


def seed_ticket(index):
    return dict(method="ticket.create",
                params=dict(ticket_id=f"t-{index:04}", title=f"Implement synthetic ticket {index}",
                            description="Measure planning with a realistic ticket body. " * 5))


def seed_comments(ticket_count, comments_per_ticket):
    for index in range(ticket_count):
        for note in range(comments_per_ticket):
            yield dict(method="comment.add",
                       params=dict(target=dict(kind="ticket", id=f"t-{index:04}"),
                                   body=f"Synthetic checkpoint {note} for ticket {index}. " * 3))


async def wait_for_search_capture(rpc, daemon, workspace):
    """Warm a fixed fixture past asynchronous indexing before timing searches."""
    schema = subprocess.run(
        [str(daemon.args.executable), "schema", "search.query"],
        check=True, capture_output=True, text=True, timeout=daemon.args.rpc_timeout,
    )
    method, = json.loads(schema.stdout)["methods"]
    request = method["params"]
    supports_freshness = any(
        "freshness" in branch.get("properties", {})
        for branch in (request, *request.get("allOf", []))
    )
    captured = await rpc.call("workspace.get", dict(workspace_id=workspace), record=False)
    revision = captured["meta"]["workspace_revision"]
    query = dict(workspace_id=workspace, text="synthetic ticket", kinds=["ticket"],
                 limit="1", at_revision=revision)
    if supports_freshness:
        query["freshness"] = "published"
    result = await rpc.call("search.query", query, record=False)
    if (result["meta"]["workspace_revision"] != revision
            or result["data"]["index_revision"] != revision
            or not result["data"]["items"]):
        raise ValueError(f"workspace {workspace!r} search missed its fixture revision {revision}")
    return revision


async def seed(rpc, daemon, workspace, operations, *, search=False):
    await rpc.mutate("workspace.create", workspace, f"fixture-create-{workspace}",
                     name=f"Production scale fixture {workspace}", root=str(daemon.root / workspace))
    for offset in range(0, len(operations), SEED_BATCH_OPERATIONS):
        batch = operations[offset:offset + SEED_BATCH_OPERATIONS]
        await rpc.mutate("transaction.apply", workspace, f"fixture-{offset}", operations=batch)
    if search:
        await wait_for_search_capture(rpc, daemon, workspace)


async def setup_traffic(rpc, daemon, args, report, topology):
    workspace_count = args.shards if topology == "spread" else 1
    ticket_counts = spread(args.tickets, workspace_count)
    seed_start = time.perf_counter()
    for shard, ticket_count in enumerate(ticket_counts):
        operations = [seed_ticket(index) for index in range(ticket_count)]
        operations.extend(seed_comments(ticket_count, args.fixture_comments))
        if topology == "pooled":
            operations.extend(pool.seed_operations())
        await seed(rpc, daemon, f"team-{shard}", operations)
    report.emit("seeded", scenario=topology, workspaces=workspace_count, ticket_counts=ticket_counts,
                comments=args.tickets * args.fixture_comments, elapsed_ms=milliseconds(seed_start))


@dataclass
class Agent:
    index: int
    workspace: str
    rpc: RpcClient
    ticket: str | None = None
    assigned_at: float | None = None
    finished_at: float | None = None
    failed_at: str | None = None
    error: str | None = None

    async def work(self, rounds, work_ms):
        actor = f"agent-{self.index:04}"
        run = f"run-{self.index:04}"
        stage = "run.register"
        try:
            await self.rpc.mutate(stage, self.workspace, "register", actor=actor,
                                  target_run_id=run, objective="Measure one genuine assignment")
            stage = "ticket.claim_next"
            claim = await self.rpc.mutate(stage, self.workspace, "claim", actor=actor, run_id=run,
                                          target_run_id=run, attempt_id=f"attempt-{self.index:04}")
            data = claim["data"]
            if data["kind"] != "selected":
                self.failed_at = stage
                self.error = data["kind"]
                return
            if not claim["meta"]["durable"]:
                raise ValueError("claim did not return a durable receipt")
            self.ticket = data["claim"]["ticket_id"]
            self.assigned_at = time.perf_counter()
            scope = dict(actor=actor, run_id=run, ticket_id=self.ticket, token=data["claim"]["token"])
            for round_index in range(rounds):
                if work_ms:
                    jitter = .5 + ((self.index * 19 + round_index * 67) % 101) / 100
                    await asyncio.sleep(work_ms * jitter / 1000)
                stage = "ticket.context"
                await self.rpc.call(stage, dict(workspace_id=self.workspace, ticket_id=self.ticket,
                                                limit="5"))
                stage = "ticket.progress"
                await self.rpc.mutate(stage, self.workspace, f"progress-{round_index}", **scope,
                                      body="Completed a synthetic work checkpoint. " * 4)
            stage = "ticket.finish"
            await self.rpc.mutate(stage, self.workspace, "finish", **scope,
                                  evidence="Finished all measured synthetic work checkpoints.")
            self.finished_at = time.perf_counter()
        except (Rejected, TimeoutError, OSError, asyncio.IncompleteReadError) as exc:
            self.failed_at = stage
            self.error = str(exc) or type(exc).__name__


async def traffic(rpc, daemon, args, report, topology, has_daemon_load):
    await setup_traffic(rpc, daemon, args, report, topology)
    await daemon.stop()
    launched, ready_ms = await daemon.start()
    report.emit("seeded_restart", scenario=topology, ready_ms=ready_ms)
    begin_samples = len(rpc.samples)
    began = time.perf_counter()
    workspace_count = args.shards if topology == "spread" else 1
    agents = [Agent(index, f"team-{index % workspace_count}", rpc)
              for index in range(args.clients)]
    rss = []
    finished = asyncio.Event()
    monitor = asyncio.create_task(daemon.sample_rss(rss, finished))
    load = LoadSampler(rpc, has_daemon_load, "agent_burst")
    measure_load = asyncio.create_task(load.run(finished))

    async def start_agent(agent):
        if args.arrival_window_ms and len(agents) > 1:
            offset = args.arrival_window_ms * agent.index / (len(agents) - 1)
            await asyncio.sleep(max(0, offset - milliseconds(began)) / 1000)
        await agent.work(args.rounds, args.work_ms)

    try:
        await asyncio.gather(*(start_agent(agent) for agent in agents))
        elapsed_ms = milliseconds(began)
    finally:
        finished.set()
        await asyncio.gather(monitor, measure_load)
    samples = rpc.samples[begin_samples:]
    methods = sorted({sample.method for sample in samples})
    ordinary = [sample for sample in samples if sample.method in ("ticket.context", "ticket.progress",
                                                                  "ticket.finish")]
    if ordinary:
        ordinary_window_ms = (max(s.started_ms + s.elapsed_ms for s in ordinary)
                              - min(s.started_ms for s in ordinary))
        ordinary_peak = peak_in_flight(ordinary)
        ordinary_succeeded_per_second = sum(s.status == "ok" for s in ordinary) * 1000 / ordinary_window_ms
        ordinary_offered_per_second = len(ordinary) * 1000 / ordinary_window_ms
    else:
        ordinary_window_ms = ordinary_peak = ordinary_succeeded_per_second = ordinary_offered_per_second = None
    assigned = [agent for agent in agents if agent.assigned_at is not None]
    claimed = {(agent.workspace, agent.ticket) for agent in assigned}
    completions = [agent.finished_at for agent in agents if agent.finished_at is not None]
    failures = Counter(agent.failed_at for agent in agents if agent.failed_at)
    assignment_budget_count = sum(agent.assigned_at - began <= 300 for agent in assigned)
    ordinary_summary = summarize(ordinary)
    ordinary_latency = ordinary_summary["elapsed_ms"]
    budgets = dict(all_assigned_within_300_seconds=assignment_budget_count == args.clients,
                   ordinary_mean_within_30_seconds=ordinary_latency is not None
                   and ordinary_latency["mean"] <= 30_000,
                   all_completed=len(completions) == args.clients)
    report.emit("traffic", scenario=topology, offered_agents=args.clients,
                assigned_agents=len(assigned), assignments_within_300_seconds=assignment_budget_count,
                unique_assignments=len(claimed), finished_agents=len(completions),
                unfinished_agents=args.clients - len(completions), failures_by_step=dict(failures),
                failure_details=[dict(agent=agent.index, workspace=agent.workspace,
                                      failed_at=agent.failed_at, error=agent.error)
                                 for agent in agents if agent.failed_at][:20],
                startup_to_assignment_ms=distribution([milliseconds(launched, until=agent.assigned_at)
                                                       for agent in assigned]),
                burst_to_assignment_ms=distribution([milliseconds(began, until=agent.assigned_at)
                                                     for agent in assigned]),
                startup_to_completion_ms=distribution([milliseconds(launched, until=done)
                                                       for done in completions]),
                elapsed_ms=elapsed_ms, offered_rpcs_per_second=len(samples) * 1000 / elapsed_ms,
                successful_rpcs_per_second=sum(s.status == "ok" for s in samples) * 1000 / elapsed_ms,
                peak_client_rpcs_in_flight=peak_in_flight(samples),
                ordinary_window_ms=ordinary_window_ms, ordinary_peak_client_rpcs=ordinary_peak,
                ordinary_successful_rpcs_per_second=ordinary_succeeded_per_second,
                ordinary_offered_rpcs_per_second=ordinary_offered_per_second,
                ordinary=ordinary_summary, all=summarize(samples),
                expected_agent_rpcs=args.clients * (3 + 2 * args.rounds),
                budgets=budgets, daemon_load=load.summary(),
                methods={method: summarize([sample for sample in samples if sample.method == method])
                         for method in methods},
                peak_sampled_daemon_rss_bytes=max(rss, default=None), rss_samples=len(rss))
    if len(claimed) != len(assigned):
        raise RuntimeError("duplicate assignments detected")
    if topology == "pooled" and all(budgets.values()):
        checked = pool.verify_assignments(daemon.root / "team-0", args.tickets, args.clients)
        report.emit("pool_selection", scenario=topology, **checked)
    return all(budgets.values())


async def parked(rpc, daemon, args, report, has_daemon_load):
    workspace = "parked"
    await seed(rpc, daemon, workspace, [seed_ticket(index) for index in range(args.tickets)]
               + list(seed_comments(args.tickets, args.fixture_comments)))
    healthy = True
    for count in args.wait_counts:
        read = await rpc.call("workspace.get", dict(workspace_id=workspace))
        revision = read["meta"]["workspace_revision"]
        first_sample = len(rpc.samples)
        observers = [asyncio.create_task(rpc.call("changes.wait", dict(workspace_id=workspace,
                                                                  after=revision,
                                                                  timeout_ms=str(args.wait_ms))))
                     for _ in range(count)]
        observed = asyncio.Event()
        load = LoadSampler(rpc, has_daemon_load, f"waiters-{count}")
        measure_load = asyncio.create_task(load.run(observed))
        try:
            await asyncio.sleep(args.wait_settle_ms / 1000)
            early = sum(observer.done() for observer in observers)
            control_start = time.perf_counter()
            write = asyncio.create_task(rpc.mutate("comment.add", workspace, f"parked-{first_sample}",
                                                  target=dict(kind="ticket", id="t-0000"),
                                                  body="Writer probe alongside bounded parked waits."))
            ping = asyncio.create_task(rpc.call("workspace.get", dict(workspace_id=workspace)))
            results = await asyncio.gather(write, ping, *observers, return_exceptions=True)
            elapsed_after_offer_ms = milliseconds(control_start)
        finally:
            observed.set()
            await measure_load
        write_result, read_result, *wait_results = results
        samples = rpc.samples[first_sample:]
        wait_samples = [sample for sample in samples if sample.method == "changes.wait"]
        writer_samples = [sample for sample in samples if sample.method == "comment.add"]
        writer_offered_ms = writer_samples[0].started_ms
        sent_before_writer = sum(sample.send_ms is not None
                                 and sample.started_ms + sample.send_ms <= writer_offered_ms
                                 for sample in wait_samples)
        responses = [result["data"]["items"] for result in wait_results if isinstance(result, dict)]
        writer_revision = (write_result["meta"]["workspace_revision"]
                           if isinstance(write_result, dict) else None)
        # In a timeout-boundary case the same captured change can arrive before
        # the receipt. Compare revision explicitly, independent of reply order.
        woke = sum(any(item["revision"] == writer_revision for item in items)
                   for items in responses)
        report.emit("parked", scenario="parked", offered_waits=count, early_completions=early,
                    settle_ms=args.wait_settle_ms, server_wait_ms=args.wait_ms,
                    waits_sent_before_writer=sent_before_writer,
                    writer_revision=writer_revision, woke_on_writer=woke,
                    empty_wait_responses=sum(not items for items in responses),
                    rpc_errors=sum(isinstance(result, Exception) for result in results),
                    writer=summarize(writer_samples),
                    control=summarize([sample for sample in samples if sample.method == "workspace.get"]),
                    waits=summarize(wait_samples), rss_bytes=daemon.rss_bytes(),
                    daemon_load=load.summary(), elapsed_after_offer_ms=elapsed_after_offer_ms)
        healthy &= (isinstance(write_result, dict) and isinstance(read_result, dict)
                    and early == 0 and woke == count and sent_before_writer == count)
    return healthy


async def read_ready(rpc, workspace):
    ready = []
    offset = "0"
    revision = None
    while offset is not None:
        params = dict(workspace_id=workspace, offset=offset, limit="50")
        if revision is not None:
            params["at_revision"] = revision
        result = await rpc.call("ticket.ready", params)
        revision = result["meta"]["workspace_revision"]
        page = result["data"]
        ready.extend(item["ticket_id"] for item in page["items"])
        offset = page["next_offset"]
    return ready


async def fanout(rpc, daemon, args, report):
    workspace = "fanout"
    blocker = dict(method="ticket.create", params=dict(ticket_id="gate", title="Unblock dependent tasks"))
    edges = [dict(method="dependency.add", params=dict(ticket_id=f"t-{index:04}",
                                                      prerequisite_id="gate"))
             for index in range(args.fanout)]
    await seed(rpc, daemon, workspace, [blocker] + [seed_ticket(index) for index in range(args.fanout)]
               + edges)
    claim = await rpc.mutate("ticket.start", workspace, "gate-start", ticket_id="gate")
    before = await read_ready(rpc, workspace)
    began = time.perf_counter()
    await rpc.mutate("ticket.finish", workspace, "gate-finish", ticket_id="gate",
                     token=claim["data"]["token"], evidence="Unblock the whole dependency fanout.")
    finish_ms = milliseconds(began)
    began = time.perf_counter()
    after = await read_ready(rpc, workspace)
    read_ms = milliseconds(began)
    expected = {f"t-{index:04}" for index in range(args.fanout)}
    correct = not before and len(after) == args.fanout and set(after) == expected
    report.emit("fanout", scenario="fanout", dependent_tickets=args.fanout, ready_before=len(before),
                ready_after=len(after), exact_ready_set=correct, gate_finish_ms=finish_ms,
                read_all_ready_ms=read_ms, rss_bytes=daemon.rss_bytes())
    return correct


async def measure_request_mix(rpc, daemon, args, report, mode, has_daemon_load):
    """Separate lookup, durable publication, and discovery costs on a populated project."""
    workspace = "request-mix"
    project = "project"
    operations = [dict(method="project.create", params=dict(project_id=project, title="Request mix"))]
    for index in range(args.tickets):
        ticket = seed_ticket(index)
        ticket["params"]["project_id"] = project
        operations.append(ticket)
    operations.extend(seed_comments(args.tickets, args.fixture_comments))
    await seed(rpc, daemon, workspace, operations, search=mode != "writes")
    captured = await rpc.call("workspace.get", dict(workspace_id=workspace))
    initial_revision = int(captured["meta"]["workspace_revision"])
    rpc.samples.clear()
    revisions = []

    async def worker(index):
        for turn in range(args.rounds):
            number = turn * args.clients + index
            ticket = f"t-{number % args.tickets:04}"
            params = dict(workspace_id=workspace)
            # All populations exercise the same four-operation mix over enough rounds.
            op = number % 4
            if mode == "writes" or (mode == "mixed" and op == 3):
                result = await rpc.mutate("comment.add", workspace, f"write-{number}",
                                          actor=f"actor-{index}", target=dict(kind="ticket", id=ticket),
                                          body=f"Measured checkpoint {number} for {ticket}.")
                if not result["meta"]["durable"] or not result["data"]["comment_id"]:
                    raise ValueError("missing durable comment acknowledgement")
                revisions.append(int(result["meta"]["workspace_revision"]))
            elif op == 1:
                result = await rpc.call("ticket.list", params | dict(project_id=project, limit="5"))
                if len(result["data"]["items"]) != min(5, args.tickets):
                    raise ValueError("ticket list returned the wrong number of items")
            elif op == 2:
                result = await rpc.call("search.query", params | dict(text=f"synthetic ticket {number % args.tickets}",
                                                                     limit="5"))
                if not result["data"]["items"]:
                    raise ValueError("seeded ticket was absent from search")
            else:
                result = await rpc.call("ticket.context", params | dict(ticket_id=ticket, limit="5"))
                if result["data"]["ticket"]["ticket_id"] != ticket:
                    raise ValueError("ticket context returned the wrong ticket")

    done = asyncio.Event()
    load = LoadSampler(rpc, has_daemon_load, mode)
    monitoring = asyncio.create_task(load.run(done))
    began = time.perf_counter()
    try:
        async with asyncio.TaskGroup() as group:
            for index in range(args.clients):
                group.create_task(worker(index))
        elapsed = milliseconds(began)
    finally:
        done.set()
        await monitoring
    samples = list(rpc.samples)
    final = await rpc.call("workspace.get", dict(workspace_id=workspace))
    head = int(final["meta"]["workspace_revision"])
    expected = range(initial_revision + 1, head + 1)
    if sorted(revisions) != list(expected):
        raise ValueError("durable replies do not cover the exact committed revisions")
    report.emit("request_mix", scenario=mode, concurrency=args.clients, tickets=args.tickets,
                rounds=args.rounds, elapsed_ms=elapsed, committed=len(revisions),
                successful_rpcs_per_second=len(samples) * 1000 / elapsed,
                all=summarize(samples), daemon_load=load.summary(),
                methods={method: summarize([s for s in samples if s.method == method])
                         for method in sorted({s.method for s in samples})})
    return len(samples) == args.clients * args.rounds


async def run_scenario(name, args, report, has_daemon_load):
    root = args.directory / name
    root.mkdir(mode=0o700)
    with tempfile.TemporaryDirectory(prefix="wg-scale-") as socket_dir, (root / "daemon.log").open("wb") as log:
        address = str(Path(socket_dir) / "s")
        rpc = RpcClient(address, args.rpc_timeout, args.connect_retries, report, name)
        daemon = Daemon(args, rpc, root, log, group_planning_writes=args.group_planning_writes)
        try:
            _, ready_ms = await daemon.start()
            report.emit("empty_start", scenario=name, ready_ms=ready_ms, rss_bytes=daemon.rss_bytes())
            if name == "parked":
                return await parked(rpc, daemon, args, report, has_daemon_load)
            if name == "fanout":
                return await fanout(rpc, daemon, args, report)
            if name in ("reads", "writes", "mixed"):
                return await measure_request_mix(rpc, daemon, args, report, name, has_daemon_load)
            return await traffic(rpc, daemon, args, report, name, has_daemon_load)
        finally:
            await daemon.stop()


async def run(args, report):
    info = vars(args) | dict(executable=str(args.executable), directory=str(args.directory))
    methods = subprocess.check_output([str(args.executable), "methods"], text=True)
    has_daemon_load = any(line.startswith("daemon.load [") for line in methods.splitlines())
    report.emit("environment", **info, python=platform.python_version(), platform=platform.platform(),
                machine=platform.machine(), cpus=os.cpu_count(), hardware=hardware(),
                transport="local Unix stream, one request per connection",
                daemon_load_method=has_daemon_load, daemon_load_sample_period_ms=100,
                executable_version=subprocess.check_output([str(args.executable), "--version"],
                                                          text=True).strip(),
                executable_sha256=sha256(args.executable.read_bytes()).hexdigest())
    scenarios = ["parked", "fanout", "hot", "spread"] if args.scenario == "all" else [args.scenario]
    outcomes = {}
    for name in scenarios:
        try:
            outcomes[name] = await run_scenario(name, args, report, has_daemon_load)
        except (Rejected, RuntimeError, TimeoutError, OSError, ValueError, KeyError) as exc:
            report.emit("scenario_failed", scenario=name, error=repr(exc))
            outcomes[name] = False
    report.emit("completed", outcomes=outcomes)
    return all(outcomes.values())


def main():
    args = options()
    args.executable = args.executable.resolve(strict=True)
    args.directory.mkdir(mode=0o700)
    with ((args.directory / "measurements.jsonl").open("x") as measurements,
          (args.directory / "requests.jsonl").open("x") as requests,
          (args.directory / "daemon-load.jsonl").open("x") as daemon_load):
        return 0 if asyncio.run(run(args, Report(measurements, requests, daemon_load))) else 1


if __name__ == "__main__":
    raise SystemExit(main())
