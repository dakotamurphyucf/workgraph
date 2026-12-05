"""Run production_scale.Agent's assignment workflow through real OpenSSH.

The operator provisions per-actor SSH keys/profiles and pins the host key.
See docs/remote-cli.md for the exact bench setup and the distinction between
client queueing, SSH setup, and the framed request/reply exchange.
"""

import argparse
import asyncio
from collections import Counter
import json
from pathlib import Path
import platform
import re
import time

from production_scale import Agent, FRAME_HEADER, FRAME_LIMIT, Rejected, Report, RpcClient, distribution


WRITES = {"run.register", "ticket.claim_next", "ticket.progress", "ticket.finish"}
ORDINARY = {"ticket.context", "ticket.progress", "ticket.finish"}


async def frame(reader):
    size, = FRAME_HEADER.unpack(await reader.readexactly(FRAME_HEADER.size))
    if not 0 < size <= FRAME_LIMIT:
        raise OSError(f"remote frame length {size} out of bounds")
    try:
        return json.loads(await reader.readexactly(size))
    except ValueError as error:
        raise OSError("invalid Workgraph JSON frame") from error


def ms(start):
    return (time.perf_counter() - start) * 1000


class Burst:
    def __init__(self, args, output):
        self.args = args
        self.output = output
        if args.lanes:
            self.register, self.claim, self.ordinary = (asyncio.Semaphore(n) for n in args.lanes)
        else:
            self.register = self.claim = self.ordinary = asyncio.Semaphore(args.channels)
        self.samples = []
        self.waiting = self.peak_waiting = self.active = self.peak_active = 0
        self.greeting = {"workgraph_ssh": "1", "authority": args.authority}

    def lane(self, method):
        if method == "run.register":
            return self.register
        if method == "ticket.claim_next":
            return self.claim
        return self.ordinary

    def ssh(self, actor):
        args = self.args
        return [
            "/usr/bin/ssh", "-T", "-F", str(args.ssh_config),
            "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
            "-o", "ClearAllForwardings=yes", "-o", "ForwardAgent=no", "-o", "ForwardX11=no",
            "--", args.alias_prefix + actor, f"workgraph-rpc-v1 {args.authority}",
        ]

    async def exchange(self, sample, parameters):
        method, actor = sample["method"], sample["actor"]
        admitted = time.perf_counter()
        command = self.ssh(actor)
        process = await asyncio.create_subprocess_exec(
            *command, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.PIPE,
        )
        try:
            if await frame(process.stdout) != self.greeting:
                raise OSError("unexpected Workgraph SSH authority greeting")
            sample["ssh_and_bridge_ms"] = ms(admitted)
            request_id = f"{actor}-{method}"
            payload = json.dumps(
                dict(jsonrpc="2.0", workgraph_api="0.7", id=request_id, method=method,
                     params=parameters), separators=(",", ":"),
            ).encode()
            started = time.perf_counter()
            sample["send_attempted"] = True
            process.stdin.write(FRAME_HEADER.pack(len(payload)) + payload)
            await process.stdin.drain()
            process.stdin.close()
            response = await frame(process.stdout)
            sample["exchange_ms"] = ms(started)
            if (response.get("jsonrpc") != "2.0" or response.get("id") != request_id
                    or ("error" in response) == ("result" in response)):
                raise OSError(f"{method}: invalid response envelope")
            if "error" in response:
                raise Rejected(response["error"])
            result = response["result"]
            if method in WRITES and not result["meta"]["durable"]:
                raise OSError(f"{method}: acknowledgement lacks durability")
            await process.wait()
            return result
        except asyncio.IncompleteReadError as error:
            try:
                diagnostic = await asyncio.wait_for(process.stderr.read(4096), 1)
            except TimeoutError:
                diagnostic = b""
            message = diagnostic.decode(errors="replace").strip()
            raise OSError(message or "SSH channel ended before a complete Workgraph frame") from error
        finally:
            if process.returncode is None:
                try:
                    process.kill()
                except ProcessLookupError:
                    pass
                await process.wait()

    async def call(self, index, method, parameters):
        started = time.perf_counter()
        sample = dict(actor=f"agent-{index:04}", method=method, status="ok", error=None,
                      queue_ms=None, ssh_and_bridge_ms=None, exchange_ms=None, send_attempted=False)
        self.waiting += 1
        self.peak_waiting = max(self.peak_waiting, self.waiting)
        try:
            async with asyncio.timeout(self.args.timeout):
                async with self.lane(method):
                    self.waiting -= 1
                    self.active += 1
                    self.peak_active = max(self.peak_active, self.active)
                    sample["queue_ms"] = ms(started)
                    try:
                        return await self.exchange(sample, parameters)
                    finally:
                        self.active -= 1
        except (OSError, Rejected) as error:
            if sample["queue_ms"] is None:
                self.waiting -= 1
            if isinstance(error, Rejected):
                sample["status"] = "rejected"
            else:
                kind = "timeout" if isinstance(error, TimeoutError) else "transport_error"
                phase = "after_send" if sample["send_attempted"] else "before_send"
                sample["status"] = f"{kind}_{phase}"
            sample["error"] = str(error) or type(error).__name__
            raise
        finally:
            sample["elapsed_ms"] = ms(started)
            self.samples.append(sample)
            self.output.write(json.dumps(sample) + "\n")


class ActorRpc:
    def __init__(self, index, burst):
        self.index, self.burst = index, burst

    async def call(self, method, parameters):
        return await self.burst.call(self.index, method, parameters)

    async def mutate(self, method, workspace, key, *, actor, **parameters):
        return await self.call(method, dict(workspace_id=workspace, actor_id=actor,
                                            mutation_id=key, **parameters))


def describe(samples):
    fields = ("elapsed_ms", "queue_ms", "ssh_and_bridge_ms", "exchange_ms")
    return dict(count=len(samples),
                statuses=dict(Counter(sample["status"] for sample in samples)),
                **{key: distribution([s[key] for s in samples if s[key] is not None])
                   for key in fields})


async def run(args):
    args.directory.mkdir(exist_ok=False)
    with (args.directory / "requests.jsonl").open("w", encoding="utf-8") as output:
        burst = Burst(args, output)
        agents = [Agent(i, args.workspace, ActorRpc(i, burst)) for i in range(args.clients)]
        started = time.perf_counter()
        print(json.dumps(dict(event="started", actors=args.clients, channels=args.channels)), flush=True)
        await asyncio.gather(*(agent.work(args.rounds, args.work_ms) for agent in agents))
        elapsed = ms(started)
        assigned = [agent for agent in agents if agent.assigned_at is not None]
        finished = [agent for agent in agents if agent.finished_at is not None]
        unique = len({agent.ticket for agent in assigned})
        ordinary = describe([sample for sample in burst.samples if sample["method"] in ORDINARY])
        result = dict(
            event="finished", client_platform=platform.platform(),
            actors=args.clients, workspace=args.workspace, rounds=args.rounds,
            work_ms=args.work_ms, timeout_seconds=args.timeout,
            channels_limit=args.channels, channel_lanes=args.lanes,
            peak_active_channels=burst.peak_active, peak_waiting_client_calls=burst.peak_waiting,
            assigned=len(assigned), unique_assignments=unique, finished=len(finished),
            unfinished=args.clients - len(finished),
            assigned_within_300s=sum(agent.assigned_at - started <= 300 for agent in assigned),
            startup_to_assignment_ms=distribution(
                [(agent.assigned_at - started) * 1000 for agent in assigned]),
            assignment_to_finish_ms=distribution(
                [(agent.finished_at - agent.assigned_at) * 1000 for agent in finished]),
            elapsed_ms=elapsed, rate_rpc_per_second=sum(s["status"] == "ok" for s in burst.samples)
            * 1000 / elapsed, ordinary=ordinary,
            failures_by_step=dict(Counter(agent.failed_at for agent in agents if agent.failed_at)),
            failure_details=[dict(actor=agent.index, step=agent.failed_at, error=agent.error)
                             for agent in agents if agent.error][:20],
            methods={
                method: describe([s for s in burst.samples if s["method"] == method])
                for method in sorted({s["method"] for s in burst.samples})
            },
        )
        result["budgets_met"] = dict(
            startup=result["assigned_within_300s"] == args.clients,
            ordinary=ordinary["elapsed_ms"] is not None and ordinary["elapsed_ms"]["mean"] <= 30000,
            completion=len(finished) == args.clients,
            no_duplicate_assignments=unique == len(assigned),
        )
        (args.directory / "result.json").write_text(json.dumps(result, indent=2) + "\n",
                                                     encoding="utf-8")
        print(json.dumps(result), flush=True)
        return all(result["budgets_met"].values())


async def seed_fixture(args):
    args.directory.mkdir(exist_ok=False)
    with (args.directory / "seed-requests.jsonl").open("w", encoding="utf-8") as output:
        report = Report(None, output, None)
        rpc = RpcClient(args.socket, 30, 0, report, "remote_fixture")
        workspace = args.workspace
        created = await rpc.mutate("workspace.create", workspace, f"{workspace}-create",
                                   actor="fixture", name=f"Synthetic SSH {workspace}",
                                   root=str(args.workspace_parent / workspace))
        if not created["meta"]["durable"]:
            raise RuntimeError("fixture workspace acknowledgement lacks durability")
        batch_size = min(32, 128 // (args.fixture_comments + 1))
        for offset in range(0, args.clients, batch_size):
            operations = []
            for index in range(offset, min(args.clients, offset + batch_size)):
                ticket = f"t-{index:04}"
                operations.append(dict(method="ticket.create", params=dict(
                    ticket_id=ticket, title=f"Synthetic ticket {index}",
                    description="Measure one durable remote assignment. " * 5,
                )))
                for number in range(args.fixture_comments):
                    operations.append(dict(method="comment.add", params=dict(
                        target=dict(kind="ticket", id=ticket),
                        body=f"Synthetic fixture checkpoint {number}",
                    )))
            result = await rpc.mutate("transaction.apply", workspace, f"{workspace}-seed-{offset}",
                                      actor="fixture", operations=operations)
            if not result["meta"]["durable"]:
                raise RuntimeError("fixture batch acknowledgement lacks durability")


def options():
    parser = argparse.ArgumentParser(description=__doc__)
    modes = parser.add_subparsers(dest="mode", required=True)
    for name in ("seed", "run"):
        subparser = modes.add_parser(name)
        subparser.add_argument("directory", type=Path, help="Fresh output directory")
        subparser.add_argument("--workspace", required=True)
        subparser.add_argument("--clients", type=int, required=True)
    prepare = modes.choices["seed"]
    prepare.add_argument("--socket", required=True)
    prepare.add_argument("--workspace-parent", type=Path, required=True)
    prepare.add_argument("--fixture-comments", type=int, default=2)
    traffic = modes.choices["run"]
    traffic.add_argument("--ssh-config", type=Path, required=True)
    traffic.add_argument("--alias-prefix", default="wg-")
    traffic.add_argument("--authority", required=True)
    traffic.add_argument("--channels", type=int, required=True)
    traffic.add_argument("--lanes", type=int, nargs=3, metavar=("REGISTER", "CLAIM", "ORDINARY"))
    traffic.add_argument("--work-ms", type=int, default=1000)
    traffic.add_argument("--rounds", type=int, default=1)
    traffic.add_argument("--timeout", type=float, default=300)
    args = parser.parse_args()
    if not 1 <= args.clients <= 10000 or not re.fullmatch("[a-zA-Z0-9_-]{1,96}", args.workspace):
        parser.error("require 1..10000 agents and a valid Workgraph workspace ID")
    if args.mode == "seed":
        if (not Path(args.socket).is_absolute() or not args.workspace_parent.is_absolute()
                or not 0 <= args.fixture_comments <= 127):
            parser.error("require absolute fixture paths and 0..127 comments per ticket")
    elif (not args.ssh_config.is_absolute()
          or not re.fullmatch("[a-zA-Z0-9][a-zA-Z0-9_.-]{0,241}", args.alias_prefix)
          or not re.fullmatch("[a-zA-Z0-9_-]{1,96}", args.authority)
          or not 1 <= args.channels <= args.clients
          or (args.lanes and (min(args.lanes) < 1 or sum(args.lanes) != args.channels))
          or not 0 < args.timeout <= 3600 or args.rounds < 1 or args.work_ms < 0):
        parser.error("invalid SSH config, authority or workload bounds")
    return args


if __name__ == "__main__":
    configuration = options()
    if configuration.mode == "seed":
        asyncio.run(seed_fixture(configuration))
    else:
        raise SystemExit(0 if asyncio.run(run(configuration)) else 1)
