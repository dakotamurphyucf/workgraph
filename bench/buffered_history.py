"""Measure buffered transcript admission and durable visibility on a fresh daemon.

Run with Python 3.11+. Example sustained and overload trials:
    python3 bench/buffered_history.py EXECUTABLE 125 180 --sessions 500 --read-rate 375
    python3 bench/buffered_history.py EXECUTABLE 1200 180 --read-rate 400 --write-rate 50

Each trial emits one JSON summary after observing live drain and restarting to
verify all acknowledged event bytes. The temporary workspace is discarded.
Visibility measurements include polling and read latency. The probe requests
are counted separately from offered traffic. Add --durability durable for a
matched strict-append trial.

Add --history-search-rate 1 for a workspace-wide known-miss search stream.
Use --history-search-freshness indexed to measure partial replies separately
from complete searches at their captured heads. Published is the default.

rpc_ms measures the client exchange, including socket and server waiting.
task_ms also includes wrapper preparation. latency_ms starts at the scheduled
arrival. Minute arrival cohorts follow scheduled times, while completion counts
use observed reply times. Backlog counts cover requests that eventually succeed.
The latest existing visibility probe in each minute supplies a durable prefix.
The gap compares acknowledged events with that captured count at probe reply.
"""

import argparse
import asyncio
import base64
from bisect import bisect_right
from collections import Counter, defaultdict
from dataclasses import dataclass, field
import heapq
import json
import math
import os
from pathlib import Path
import platform
import tempfile
from types import SimpleNamespace

import production_scale as scale
import retention_fixture
from steady_rate import event_body, verify_history


WORKSPACE = {"workspace_id": "work"}
CAPACITY_ERRORS = {"Blocked", "Conflict"}
TRANSPORT_ERRORS = (OSError, TimeoutError, asyncio.IncompleteReadError)
READ_METHODS = ("ticket.context", "ticket.list", "ticket.context", "search.query")


def options():
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("binary", type=Path)
    parser.add_argument(
        "append_rate", type=int, help="Offered single-event append RPCs per second."
    )
    parser.add_argument("seconds", type=float, help="Arrival window in seconds.")
    parser.add_argument(
        "--read-rate",
        type=int,
        default=0,
        help="Planning reads per second, split 50/25/25 among context/list/search.",
    )
    parser.add_argument(
        "--write-rate",
        type=int,
        default=0,
        help="Durable planning comments per second.",
    )
    parser.add_argument(
        "--durability", choices=("buffered", "durable"), default="buffered"
    )
    parser.add_argument(
        "--history-search-rate",
        type=int,
        default=0,
        help="Additional workspace-wide transcript searches per second.",
    )
    parser.add_argument(
        "--history-search-freshness",
        choices=("published", "indexed"),
        default="published",
        help="Allow indexed replies to report a partial prefix (default: published).",
    )
    parser.add_argument("--sessions", type=int, default=64)
    parser.add_argument("--tickets", type=int, default=1000)
    parser.add_argument("--fixture-comments", type=int, default=2)
    parser.add_argument(
        "--max-in-flight",
        type=int,
        default=128,
        help="Shared cap across the offered streams.",
    )
    parser.add_argument(
        "--planning-slots",
        type=int,
        help="Reserve this many in-flight calls for planning reads/writes and the remainder for history. By default all streams share the limit.",
    )
    parser.add_argument(
        "--sample-every",
        type=int,
        default=64,
        help="Track one rotating sample per group of N offered appends if acknowledged.",
    )
    parser.add_argument(
        "--poll-ms",
        type=float,
        default=10,
        help="Minimum delay between visibility probe sweeps.",
    )
    parser.add_argument("--rpc-timeout", type=float, default=30)
    parser.add_argument("--drain-timeout", type=float, default=60)
    parser.add_argument("--group-planning-writes", action="store_true")
    parser.add_argument(
        "--daemon-log", type=Path, help="Fresh file to retain daemon diagnostics."
    )
    parser.add_argument(
        "--archive-trial",
        choices=["control", "trigger"],
        help="Seed identical closed history in both trials. Trigger one manual archive at 15 seconds only in the trigger trial.",
    )
    args = parser.parse_args()
    if args.archive_trial and args.history_search_rate:
        parser.error(
            "--archive-trial uses planning searches only; omit --history-search-rate"
        )
    if args.archive_trial and args.seconds <= 15:
        parser.error(
            "--archive-trial requires an arrival window longer than 15 seconds"
        )
    if not (1 <= args.sessions <= 1000 and 5 <= args.tickets <= 10000):
        parser.error("require 1..1000 sessions and 5..10000 tickets")
    if min(args.append_rate, args.max_in_flight, args.sample_every) <= 0:
        parser.error("append-rate, max-in-flight and sample-every must be positive")
    if (
        min(
            args.read_rate,
            args.write_rate,
            args.history_search_rate,
            args.fixture_comments,
        )
        < 0
    ):
        parser.error(
            "read, write and history-search rates and fixture-comments must be nonnegative"
        )
    if any(
        not math.isfinite(value) or value <= 0
        for value in (args.seconds, args.poll_ms, args.rpc_timeout, args.drain_timeout)
    ):
        parser.error("seconds, poll-ms and timeouts must be positive and finite")
    if (
        args.planning_slots is not None
        and not 0 < args.planning_slots < args.max_in_flight
    ):
        parser.error("planning-slots must leave at least one slot for each group")
    args.binary = args.binary.resolve(strict=True)
    return args


def append_parameters(session, index):
    payload = {
        "kind": "inline",
        "bytes_base64": base64.b64encode(event_body(index)).decode(),
    }
    parameters = dict(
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
    return parameters


def decode_event(item, session, sequence):
    assert item["event_ref"] == {"session_id": session, "sequence": str(sequence)}, item
    assert item["actor_id"] == session, item
    client_id = item["event"]["client_id"]
    prefix, index = client_id.split("-", 1)
    assert prefix == "event" and index == str(int(index)), client_id
    return int(index)


async def read_events(rpc, session, anchor, **parameters):
    reply = await rpc.call(
        "history.read",
        WORKSPACE
        | dict(
            session_id=session,
            direction="after",
            anchor=str(anchor),
            limit="100",
            max_bytes="1048576",
            **parameters,
        ),
        record=False,
    )
    data = reply["data"]
    assert data["session_id"] == session and int(data["through"]) >= anchor, data
    indices = [
        decode_event(item, session, sequence)
        for sequence, item in enumerate(data["items"], anchor + 1)
    ]
    assert indices or not data["has_more"], data
    assert int(data["next_anchor"]) == anchor + len(indices), data
    return data, indices, reply["meta"]["history_capture"]


@dataclass
class HistoryCoverage:
    captured_events: int
    unindexed_events: int


def history_search_coverage(reply, freshness):
    data = reply["data"]
    capture = reply["meta"]["history_capture"]
    assert data["items"] == [] and not data["has_more"] and data["next"] is None, reply
    assert (
        int(data["unsearchable_events"]) == int(data["omitted_for_budget"]) == 0
    ), reply
    committed = {row["session_id"]: int(row["through"]) for row in capture["sessions"]}
    missing = 0
    seen = set()
    for row in data["coverage"]:
        session = row["session_id"]
        assert session not in seen, reply
        seen.add(session)
        indexed = int(row["indexed_through"])
        through = int(row["committed_through"])
        assert through == committed[session] and 0 <= indexed <= through, reply
        missing += through - indexed
    assert seen == committed.keys() and int(data["unindexed_events"]) == missing, reply
    assert data["index_complete"] is (missing == 0), reply
    assert data["restart_after_indexing"] is (missing > 0), reply
    if freshness == "published":
        assert missing == 0, reply
    return HistoryCoverage(sum(committed.values()), missing)


@dataclass
class Reply:
    due: float
    began: float
    ended: float
    rpc_ms: float
    response_bytes: int
    history_coverage: HistoryCoverage | None = None


def summarize_history_search(replies):
    complete_rpc_ms = []
    incomplete_rpc_ms = []
    unindexed_events = []
    captured_events = []
    for reply in replies:
        coverage = reply.history_coverage
        assert coverage is not None
        captured_events.append(coverage.captured_events)
        if coverage.unindexed_events == 0:
            complete_rpc_ms.append(reply.rpc_ms)
        else:
            incomplete_rpc_ms.append(reply.rpc_ms)
            unindexed_events.append(coverage.unindexed_events)
    return dict(
        complete_index_replies=len(complete_rpc_ms),
        incomplete_index_replies=len(incomplete_rpc_ms),
        verified_known_misses=len(complete_rpc_ms),
        complete_index_rpc_ms=scale.distribution(complete_rpc_ms),
        incomplete_index_rpc_ms=scale.distribution(incomplete_rpc_ms),
        unindexed_events_in_partial_replies=scale.distribution(unindexed_events),
        captured_events_per_reply=scale.distribution(captured_events),
    )


@dataclass
class Traffic:
    offered: int = 0
    skipped: int = 0
    rejected: Counter = field(default_factory=Counter)
    rejection_messages: Counter = field(default_factory=Counter)
    transport: Counter = field(default_factory=Counter)
    replies: list[Reply] = field(default_factory=list)

    def summary(self, start, offered_end):
        completed_in_window = sum(start <= r.ended < offered_end for r in self.replies)
        assert self.offered == (
            self.skipped
            + sum(self.rejected.values())
            + sum(self.transport.values())
            + len(self.replies)
        )
        return dict(
            offered=self.offered,
            skipped_client=self.skipped,
            rejected=dict(self.rejected),
            rejection_messages=dict(self.rejection_messages),
            transport_errors=dict(self.transport),
            replies=len(self.replies),
            replies_in_window=completed_in_window,
            latency_ms=scale.distribution(
                [(r.ended - r.due) * 1000 for r in self.replies]
            ),
            rpc_ms=scale.distribution([r.rpc_ms for r in self.replies]),
            task_ms=scale.distribution(
                [(r.ended - r.began) * 1000 for r in self.replies]
            ),
            dispatch_lag_ms=scale.distribution(
                [(r.began - r.due) * 1000 for r in self.replies]
            ),
            response_body_bytes=sum(r.response_bytes for r in self.replies),
            response_body_size=scale.distribution(
                [r.response_bytes for r in self.replies]
            ),
        )


class Visibility:
    def __init__(self, rpc, clock, args, start):
        self.rpc = rpc
        self.clock = clock
        self.start = start
        self.offered_end = start + args.seconds
        self.every = args.sample_every
        self.offset_count = math.gcd(self.every, args.sessions)
        self.groups_per_offset = args.sessions // self.offset_count
        self.interval = args.poll_ms / 1000
        self.anchor = defaultdict(int)
        self.pending = defaultdict(set)
        self.samples = {}
        self.observed = {}
        self.latest_capture_by_minute = {}
        self.errors = Counter()
        self.requests = 0
        self.changed = asyncio.Event()
        self.finished = False

    def is_sampled(self, index):
        group, offset = divmod(index, self.every)
        # Group starts advance over one residue class of sessions. Once they
        # cycle, advance the sample offset to visit the next residue class.
        return offset == (group // self.groups_per_offset) % self.offset_count

    def admit(self, index, session, reply):
        if self.is_sampled(index):
            self.samples[index] = (session, reply)
            # A probe for an earlier event may have already seen this write
            # before the admission reply reached the client.
            if index not in self.observed:
                self.pending[session].add(index)
                self.changed.set()

    def finish(self):
        self.finished = True
        self.changed.set()

    async def run(self):
        while self.pending or not self.finished:
            if not self.pending:
                self.changed.clear()
                await self.changed.wait()
                continue
            for session in list(self.pending):
                self.requests += 1
                try:
                    data, indices, capture = await read_events(
                        self.rpc, session, self.anchor[session]
                    )
                except scale.Rejected as exc:
                    if exc.kind not in CAPACITY_ERRORS:
                        raise
                    self.errors[exc.kind] += 1
                    continue
                except TRANSPORT_ERRORS as exc:
                    self.errors[type(exc).__name__] += 1
                    continue
                seen = self.clock()
                if seen < self.offered_end:
                    minute = int((seen - self.start) // 60)
                    self.latest_capture_by_minute[minute] = (seen, capture)
                self.anchor[session] = int(data["next_anchor"])
                for index in indices:
                    if self.is_sampled(index):
                        self.observed.setdefault(index, seen)
                    self.pending[session].discard(index)
                if not self.pending[session]:
                    del self.pending[session]
            if self.pending:
                await asyncio.sleep(self.interval)

    def summary(self, append_replies, *, fixture_sessions=frozenset()):
        pairs = [
            (reply, self.observed[index]) for index, (_, reply) in self.samples.items()
        ]
        acknowledged_at = sorted(reply.ended for reply in append_replies)
        prefixes = []
        for minute, (seen, capture) in sorted(self.latest_capture_by_minute.items()):
            durable = sum(
                int(row["through"])
                for row in capture["sessions"]
                if row["session_id"] not in fixture_sessions
            )
            acknowledged = bisect_right(acknowledged_at, seen)
            prefixes.append(
                dict(
                    minute=minute + 1,
                    observed_at_s=seen - self.start,
                    history_capture_sequence=int(capture["sequence"]),
                    acknowledged_events=acknowledged,
                    captured_durable_events=durable,
                    acknowledged_minus_captured_events=acknowledged - durable,
                )
            )
        return dict(
            sample_count=len(pairs),
            sampled_every=self.every,
            sampled_sessions=len({session for session, _ in self.samples.values()}),
            poll_min_ms=self.interval * 1000,
            probe_requests=self.requests,
            probe_errors=dict(self.errors),
            observed_durable_prefix_by_minute=prefixes,
            visible_before_reply=sum(seen < reply.ended for reply, seen in pairs),
            admitted_to_observed_ms=scale.distribution(
                [max(0, seen - reply.ended) * 1000 for reply, seen in pairs]
            ),
            rpc_start_to_observed_ms=scale.distribution(
                [(seen - reply.began) * 1000 for reply, seen in pairs]
            ),
            offered_to_observed_ms=scale.distribution(
                [(seen - reply.due) * 1000 for reply, seen in pairs]
            ),
        )


def schedule(rate, seconds, stream, *, phase=0):
    if rate:
        for index in range(math.ceil(rate * seconds)):
            offset = (index + phase) / rate
            if offset < seconds:
                yield offset, stream, index


async def offer_traffic(args, rpc, visibility, sessions, start, clock):
    accepted = {session: set() for session in sessions}
    unknown = {session: set() for session in sessions}
    revisions = []
    planning_unknown = 0
    traffic = defaultdict(Traffic)
    groups = (
        {"shared": set()}
        if args.planning_slots is None
        else {"planning": set(), "history": set()}
    )
    limits = (
        {"shared": args.max_in_flight}
        if args.planning_slots is None
        else {
            "planning": args.planning_slots,
            "history": args.max_in_flight - args.planning_slots,
        }
    )
    peak_in_flight = 0

    minute_offers = defaultdict(Counter)
    minute_skips = defaultdict(Counter)

    async def call(stream, method, index, due, stats):
        nonlocal planning_unknown
        began = clock()
        if stream == "reads":
            ticket_number = (index // len(READ_METHODS)) % args.tickets
            ticket = f"t-{ticket_number:04}"
        elif stream == "writes":
            ticket_number = index % args.tickets
            ticket = f"t-{ticket_number:04}"
        else:
            session = sessions[index % len(sessions)]
        try:
            if stream == "append":
                reply = await rpc.mutate(
                    "session.append",
                    "work",
                    f"append-{index}",
                    actor=session,
                    **append_parameters(session, index),
                )
            elif stream == "writes":
                reply = await rpc.mutate(
                    "comment.add",
                    "work",
                    f"comment-{index}",
                    target={"kind": "ticket", "id": ticket},
                    body="Progress update",
                )
            elif method == "history.search":
                reply = await rpc.call(
                    method,
                    WORKSPACE
                    | dict(
                        text=f"missing-transcript-{index}",
                        limit="5",
                        freshness=args.history_search_freshness,
                        max_bytes="1048576",
                    ),
                )
            elif method == "ticket.context":
                reply = await rpc.call(
                    method, WORKSPACE | {"ticket_id": ticket, "limit": "5"}
                )
            elif method == "ticket.list":
                reply = await rpc.call(method, WORKSPACE | {"limit": "5"})
            else:
                reply = await rpc.call(
                    method,
                    WORKSPACE
                    | {"text": f"synthetic ticket {ticket_number}", "limit": "5"},
                )
        except scale.Rejected as exc:
            if exc.kind not in CAPACITY_ERRORS:
                raise
            stats.rejected[exc.kind] += 1
            stats.rejection_messages[json.loads(str(exc))["data"]["message"]] += 1
            return
        except TRANSPORT_ERRORS as exc:
            stats.transport[type(exc).__name__] += 1
            # RpcClient records the sample synchronously before propagating the
            # exception. A failure after connect can have reached the server.
            if rpc.samples[-1].connect_ms is not None:
                if stream == "append":
                    unknown[session].add(index)
                elif stream == "writes":
                    planning_unknown += 1
            return
        ended = clock()
        sample = rpc.samples[-1]
        assert sample.method == method and sample.status == "ok"
        assert sample.elapsed_ms is not None and sample.response_bytes is not None
        timing = Reply(due, began, ended, sample.elapsed_ms, sample.response_bytes)
        if stream == "append":
            if args.durability == "buffered":
                assert reply["meta"]["durable"] is False and reply["data"] == {
                    "session_id": session
                }, reply
            else:
                assert reply["meta"]["durable"] is True, reply
                (ref_,) = reply["data"]["events"]
                assert ref_["session_id"] == session, reply
            accepted[session].add(index)
            visibility.admit(index, session, timing)
        elif stream == "writes":
            assert (
                reply["meta"]["durable"] is True and reply["data"]["comment_id"]
            ), reply
            revisions.append(int(reply["meta"]["workspace_revision"]))
        elif method == "history.search":
            timing.history_coverage = history_search_coverage(
                reply, args.history_search_freshness
            )
        elif method == "ticket.context":
            assert reply["data"]["ticket"]["ticket_id"] == ticket, reply
        elif method == "ticket.list":
            assert len(reply["data"]["items"]) == 5, reply
        else:
            assert reply["data"]["items"], reply
        stats.replies.append(timing)

    arrivals = heapq.merge(
        schedule(args.append_rate, args.seconds, "append"),
        schedule(args.history_search_rate, args.seconds, "history_search", phase=0.83),
        # Offset the planning streams within their first arrival interval so
        # commensurate rates do not repeatedly compete at the same instant.
        schedule(args.read_rate, args.seconds, "reads", phase=0.23),
        schedule(args.write_rate, args.seconds, "writes", phase=0.59),
    )
    async with asyncio.TaskGroup() as jobs:
        for offset, stream, index in arrivals:
            due = start + offset
            await asyncio.sleep(max(0, due - clock()))
            if stream == "append":
                method = "session.append"
            elif stream == "history_search":
                method = "history.search"
            elif stream == "writes":
                method = "comment.add"
            else:
                method = READ_METHODS[index % len(READ_METHODS)]
            stats = traffic[method]
            stats.offered += 1
            minute = int(offset // 60)
            minute_offers[minute][method] += 1
            group = "shared"
            if args.planning_slots is not None:
                group = "planning" if stream in ("reads", "writes") else "history"
            pending = groups[group]
            if len(pending) >= limits[group]:
                stats.skipped += 1
                minute_skips[minute][method] += 1
            else:
                task = jobs.create_task(call(stream, method, index, due, stats))
                pending.add(task)
                task.add_done_callback(pending.discard)
                peak_in_flight = max(peak_in_flight, sum(map(len, groups.values())))
        await asyncio.sleep(max(0, start + args.seconds - clock()))
    return (
        accepted,
        unknown,
        revisions,
        planning_unknown,
        traffic,
        peak_in_flight,
        minute_offers,
        minute_skips,
    )


def summarize_minutes(traffic, minute_offers, minute_skips, start, offered_end):
    windows = []
    for minute, methods in sorted(minute_offers.items()):
        lo = start + minute * 60
        hi = min(lo + 60, offered_end)
        window = {}
        for method, stats in traffic.items():
            replies = stats.replies
            cohort = [r for r in replies if lo <= r.due < hi]
            window[method] = dict(
                offered=methods[method],
                skipped=minute_skips[minute][method],
                completed=sum(lo <= r.ended < hi for r in replies),
                successful_started=sum(lo <= r.began < hi for r in replies),
                successful_cohort=len(cohort),
                successful_pending_at_end=sum(r.due < hi <= r.ended for r in replies),
                successful_not_started_at_end=sum(
                    r.due < hi <= r.began for r in replies
                ),
                rpc_ms=scale.distribution([r.rpc_ms for r in cohort]),
            )
            if method == "history.search":
                window[method]["search_coverage"] = summarize_history_search(cohort)
        windows.append(window)
    return windows


async def wait_for_drain(
    rpc, accepted, unknown, interval, *, fixture_sessions=frozenset()
):
    requests = 0
    errors = Counter()
    session = next(iter(accepted))
    while True:
        requests += 1
        try:
            reply = await rpc.call(
                "session.get",
                WORKSPACE | {"session_id": session, "max_bytes": "1048576"},
                record=False,
            )
        except scale.Rejected as exc:
            if exc.kind not in CAPACITY_ERRORS:
                raise
            errors[exc.kind] += 1
        except TRANSPORT_ERRORS as exc:
            errors[type(exc).__name__] += 1
        else:
            capture = reply["meta"]["history_capture"]
            through = {
                row["session_id"]: int(row["through"])
                for row in capture["sessions"]
                if row["session_id"] not in fixture_sessions
            }
            assert through.keys() == accepted.keys(), through
            assert all(
                through[key] <= len(events) + len(unknown[key])
                for key, events in accepted.items()
            ), through
            if all(through[key] >= len(events) for key, events in accepted.items()):
                return capture["head"], through, requests, errors
        await asyncio.sleep(interval)


async def collect_committed(rpc, head, through, accepted, unknown):
    # Use one pinned head to map exact client event IDs to sequence numbers.
    events = {session: {} for session in accepted}
    for session, expected in accepted.items():
        anchor = 0
        observed = set()
        while anchor < through[session]:
            data, indices, _ = await read_events(rpc, session, anchor, head=head)
            assert int(data["through"]) == through[session] and indices, data
            events[session].update(enumerate(indices, anchor + 1))
            observed.update(indices)
            anchor = int(data["next_anchor"])
        assert len(observed) == through[session], (
            session,
            len(observed),
            through[session],
        )
        assert expected <= observed <= expected | unknown[session], (
            session,
            sorted(expected - observed)[:10],
            sorted(observed - expected - unknown[session])[:10],
        )
    return events


def archive_windows(traffic, start, duration):
    """Group by intended arrival so successful calls keep their original window."""
    result = []
    for begin, end in (
        (0, 15),
        (15, 25),
        (25, 35),
        (35, 60),
        (60, 120),
        (120, duration),
    ):
        end = min(end, duration)
        if end <= begin:
            continue
        by_method = {}
        for method, stats in traffic.items():
            replies = [r for r in stats.replies if begin <= r.due - start < end]
            by_method[method] = dict(
                successful_arrivals=len(replies),
                rpc_ms=scale.distribution([r.rpc_ms for r in replies]),
            )
        result.append(dict(begin_s=begin, end_s=end, methods=by_method))
    return result


async def measure(args, root, log):
    clock = asyncio.get_running_loop().time
    sink = SimpleNamespace(requests=open(os.devnull, "w"))
    address = str(root / "s")
    rpc = scale.RpcClient(address, args.rpc_timeout, 0, sink, "buffered-history")
    probe = scale.RpcClient(address, args.rpc_timeout, 0, sink, "visibility")
    daemon = scale.Daemon(
        SimpleNamespace(executable=args.binary, rpc_timeout=args.rpc_timeout),
        rpc,
        root,
        log,
        group_planning_writes=args.group_planning_writes,
        history_durability=args.durability,
    )
    sessions = [f"agent-{index}" for index in range(args.sessions)]

    async def planning_revision():
        return int(
            (await rpc.call("workspace.get", WORKSPACE, record=False))["meta"][
                "workspace_revision"
            ]
        )

    try:
        await daemon.start()
        await scale.seed(
            rpc,
            daemon,
            "work",
            [scale.seed_ticket(i) for i in range(args.tickets)]
            + list(scale.seed_comments(args.tickets, args.fixture_comments)),
        )
        for index, session in enumerate(sessions):
            await rpc.mutate(
                "session.create",
                "work",
                f"create-{index}",
                actor=session,
                session_id=session,
                title=session,
            )
        archive_reference = (
            await retention_fixture.prepare(rpc, root) if args.archive_trial else None
        )
        fixture_sessions = (
            frozenset(retention_fixture.CLOSED_SESSIONS)
            if args.archive_trial
            else frozenset()
        )
        archive_job = None
        initial_revision = await planning_revision()
        start = clock()
        visibility = Visibility(probe, clock, args, start)
        offered_end = start + args.seconds
        async with asyncio.TaskGroup() as jobs:
            watcher = jobs.create_task(visibility.run())
            if args.archive_trial == "trigger":
                archive_job = jobs.create_task(
                    retention_fixture.run(rpc, start, archive_reference, 15)
                )
            (
                accepted,
                unknown,
                revisions,
                planning_unknown,
                traffic,
                peak_in_flight,
                minute_offers,
                minute_skips,
            ) = await offer_traffic(args, rpc, visibility, sessions, start, clock)
            ingress_end = clock()
            async with asyncio.timeout(args.drain_timeout):
                head, through, drain_requests, drain_errors = await wait_for_drain(
                    probe,
                    accepted,
                    unknown,
                    args.poll_ms / 1000,
                    fixture_sessions=fixture_sessions,
                )
                committed = clock()
                visibility.finish()
                await watcher
        if args.archive_trial:
            latest = await retention_fixture.status(probe)
            assert latest == (
                archive_job.result()["job"] if archive_job else None
            ), latest
        verification_start = clock()
        events = await collect_committed(probe, head, through, accepted, unknown)
        final_revision = await planning_revision()
        assert len(revisions) == len(set(revisions)) and all(
            initial_revision < r <= final_revision for r in revisions
        )
        assert (
            len(revisions)
            <= final_revision - initial_revision
            <= len(revisions) + planning_unknown
        )
        await verify_history(rpc, daemon, events)
        assert await planning_revision() == final_revision
        verified = clock()

        summary = {
            method: stats.summary(start, offered_end)
            for method, stats in sorted(traffic.items())
        }
        if "history.search" in summary:
            summary["history.search"]["search_coverage"] = summarize_history_search(
                traffic["history.search"].replies
            )
        append = summary["session.append"]
        accepted_count = sum(map(len, accepted.values()))
        unknown_count = sum(map(len, unknown.values()))
        recovered = sum(map(len, events.values()))
        first_half = [
            r
            for r in traffic["session.append"].replies
            if r.due < start + args.seconds / 2
        ]
        second_half = [
            r
            for r in traffic["session.append"].replies
            if r.due >= start + args.seconds / 2
        ]
        return dict(
            binary=str(args.binary),
            platform=platform.platform(),
            durability=args.durability,
            configured_seconds=args.seconds,
            archive_windows=(
                archive_windows(traffic, start, args.seconds)
                if args.archive_trial
                else None
            ),
            archive_trial=args.archive_trial,
            archive_result=archive_job.result() if archive_job else None,
            append_rate=args.append_rate,
            planning_read_rate=args.read_rate,
            planning_write_rate=args.write_rate,
            group_planning_writes=args.group_planning_writes,
            sessions=args.sessions,
            tickets=args.tickets,
            fixture_comments_per_ticket=args.fixture_comments,
            payload_bytes=len(event_body(0)),
            max_in_flight=args.max_in_flight,
            planning_slots=args.planning_slots,
            peak_in_flight=peak_in_flight,
            traffic=summary,
            arrival_minutes=summarize_minutes(
                traffic, minute_offers, minute_skips, start, offered_end
            ),
            history_search_rate=args.history_search_rate,
            history_search_freshness=args.history_search_freshness,
            admitted_events=accepted_count,
            unknown_append_outcomes=unknown_count,
            admitted_events_per_second_in_window=append["replies_in_window"]
            / args.seconds,
            admitted_events_per_second_through_ingress=accepted_count
            / (ingress_end - start),
            append_half_latency_ms=[
                scale.distribution([(r.ended - r.due) * 1000 for r in half])
                for half in (first_half, second_half)
            ],
            visibility=visibility.summary(
                traffic["session.append"].replies, fixture_sessions=fixture_sessions
            ),
            drain_probe_requests=drain_requests,
            drain_probe_errors=dict(drain_errors),
            ingress_drain_ms=max(0, ingress_end - offered_end) * 1000,
            visibility_drain_after_ingress_ms=(
                (committed - ingress_end) * 1000 if unknown_count == 0 else None
            ),
            visibility_drain_after_offer_ms=(
                (committed - offered_end) * 1000 if unknown_count == 0 else None
            ),
            acknowledged_events_verified_after_restart=accepted_count,
            recovered_events=recovered,
            recovered_unknown_events=recovered - accepted_count,
            recovered_payload_bytes=sum(
                len(event_body(index))
                for by_sequence in events.values()
                for index in by_sequence.values()
            ),
            planning_commits=final_revision - initial_revision,
            unknown_planning_outcomes=planning_unknown,
            verification_ms=(verified - verification_start) * 1000,
        )
    finally:
        try:
            await daemon.stop()
        finally:
            sink.requests.close()


if __name__ == "__main__":
    args = options()
    with (
        tempfile.TemporaryDirectory(prefix="wg-buffer-", dir="/tmp") as tmp,
        args.daemon_log.open("x") if args.daemon_log else open(os.devnull, "w") as log,
    ):
        print(
            json.dumps(asyncio.run(measure(args, Path(tmp), log)), sort_keys=True),
            flush=True,
        )
