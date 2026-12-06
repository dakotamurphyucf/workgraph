"""Compare fresh and experimentally reusable Unix sockets at matched arrivals.

The reuse arm requires the opt-in daemon prototype. The fresh arms also run
against an ordinary daemon. Run each trial in a new absolute output directory.
"""

import argparse
import asyncio
from dataclasses import dataclass
from hashlib import sha256
import json
import math
import os
from pathlib import Path
import platform
import tempfile
import time

from production_scale import (
    Daemon, FRAME_HEADER, FRAME_LIMIT, Report, Rejected, RpcClient, Sample,
    distribution, hardware, milliseconds, seed, seed_comments, seed_ticket, summarize,
)


HANDSHAKE = 'workgraph.transport.reuse'
METHODS = ('ticket.context', 'ticket.list', 'search.query', 'comment.add')


def frame(method, request_id, params):
    payload = json.dumps(dict(jsonrpc='2.0', workgraph_api='0.7', id=request_id,
                              method=method, params=params), separators=(',', ':')).encode()
    if not 0 < len(payload) <= FRAME_LIMIT:
        raise ValueError(f'{method}: invalid outbound frame size {len(payload)}')
    return FRAME_HEADER.pack(len(payload)) + payload


async def read_reply(reader, request_id):
    size, = FRAME_HEADER.unpack(await reader.readexactly(FRAME_HEADER.size))
    if not 0 < size <= FRAME_LIMIT:
        raise ValueError(f'invalid inbound frame size {size}')
    payload = await reader.readexactly(size)
    reply = json.loads(payload)
    if (reply.get('jsonrpc') != '2.0' or reply.get('id') != request_id or
            ('error' in reply) == ('result' in reply)):
        raise ValueError(f'unexpected response envelope {reply!r}')
    return reply, size


@dataclass
class Slot:
    reader: asyncio.StreamReader | None = None
    writer: asyncio.StreamWriter | None = None
    remaining: int = 0
    idle_seconds: float = 0
    retire_at: float = 0

    def close(self):
        if self.writer is not None:
            self.writer.close()
        self.reader = self.writer = None
        self.remaining = 0
        self.idle_seconds = self.retire_at = 0


@dataclass
class TrialSample(Sample):
    wave: int = 0
    offered_ms: float = 0
    offer_lag_ms: float = 0
    pool_ms: float = 0
    handshake_ms: float | None = None


class Trial:
    def __init__(self, rpc, args, report):
        self.rpc = rpc
        self.args = args
        self.report = report
        self.slots = None
        if args.mode != 'fresh':
            self.slots = asyncio.Queue(maxsize=args.slots)
            for _ in range(args.slots):
                self.slots.put_nowait(Slot())
        self.samples = []

    def close(self):
        if self.slots is not None:
            while not self.slots.empty():
                self.slots.get_nowait().close()

    async def exchange(self, slot, payload, sample, started):
        connect_started = time.perf_counter()
        if slot.writer is not None and (slot.reader.at_eof() or connect_started >= slot.retire_at):
            slot.close()
        if slot.writer is None:
            slot.reader, slot.writer = await self.rpc.connect(sample, self.args.connect_retries)
            if self.args.mode == 'reuse':
                handshake_started = time.perf_counter()
                handshake_id = f'open-{sample.request_id}'
                slot.writer.write(frame(HANDSHAKE, handshake_id, {}))
                await slot.writer.drain()
                reply, _ = await read_reply(slot.reader, handshake_id)
                if 'error' in reply:
                    raise Rejected(reply['error'])
                slot.remaining = int(reply['result']['max_requests'])
                slot.idle_seconds = int(reply['result']['idle_timeout_ms']) / 1000
                if slot.remaining < 1 or slot.idle_seconds <= 0:
                    raise ValueError(f'invalid reuse negotiation {reply!r}')
                sample.handshake_ms = milliseconds(handshake_started)
            else:
                slot.remaining = 1
        sample.connect_ms = milliseconds(connect_started)
        # Retire before the daemon's announced frame deadline. Use the local
        # send time so reply delivery latency cannot extend the idle allowance.
        slot.retire_at = time.perf_counter() + .8 * slot.idle_seconds
        slot.writer.write(payload)
        await slot.writer.drain()
        sample.send_ms = milliseconds(started)
        reply, sample.response_bytes = await read_reply(slot.reader, sample.request_id)
        slot.remaining -= 1
        if 'error' in reply:
            raise Rejected(reply['error'])
        return reply['result']

    async def call(self, method, params, wave, index, epoch, offered):
        while (delay := offered - time.perf_counter()) > 0:
            await asyncio.sleep(max(.001, delay))
        started = time.perf_counter()
        request_id = str(wave * self.args.clients + index + 1)
        sample = TrialSample(method, params['workspace_id'], params.get('actor_id'), request_id,
                             params.get('mutation_id'), milliseconds(epoch, until=started),
                             wave=wave, offered_ms=milliseconds(epoch, until=offered),
                             offer_lag_ms=milliseconds(offered, until=started))
        payload = frame(method, request_id, params)
        slot = None
        try:
            async with asyncio.timeout(self.args.rpc_timeout):
                slot = Slot() if self.slots is None else await self.slots.get()
                sample.pool_ms = milliseconds(started)
                return await self.exchange(slot, payload, sample, started)
        except Rejected as exc:
            sample.status, sample.error = 'rejected', exc.kind
            raise
        except TimeoutError:
            sample.status, sample.error = 'timeout', 'deadline'
            raise
        except asyncio.CancelledError:
            sample.status = 'canceled'
            raise
        except (OSError, EOFError) as exc:
            sample.status, sample.error = 'transport_error', repr(exc)
            raise
        except (ValueError, KeyError, TypeError) as exc:
            sample.status, sample.error = 'protocol_error', repr(exc)
            raise
        finally:
            sample.elapsed_ms = milliseconds(started)
            self.samples.append(sample)
            self.report.requests.write(json.dumps(vars(sample), sort_keys=True) + '\n')
            if slot is not None:
                if sample.status != 'ok' or slot.remaining == 0:
                    slot.close()
                if self.slots is not None:
                    self.slots.put_nowait(slot)


async def mixed(trial, workspace, project, args):
    epoch = time.perf_counter() + .1
    revisions = []

    async def request(wave, index):
        number = wave * args.clients + index
        row = number % args.tickets
        ticket = f't-{row:04}'
        method = METHODS[number % len(METHODS)]
        offered = epoch + (wave * args.period_ms + args.stagger_ms * index / args.clients) / 1000
        params = dict(workspace_id=workspace)
        if method == 'ticket.context':
            params.update(ticket_id=ticket, limit='5')
        elif method == 'ticket.list':
            params.update(project_id=project, limit='5')
        elif method == 'search.query':
            params.update(text=f'synthetic ticket {row}', limit='5')
        else:
            params.update(actor_id=f'actor-{index}', mutation_id=f'write-{number}',
                          target=dict(kind='ticket', id=ticket),
                          body=f'Measured checkpoint {number} for {ticket}.')
        result = await trial.call(method, params, wave, index, epoch, offered)
        if method == 'ticket.context' and result['data']['ticket']['ticket_id'] != ticket:
            raise ValueError('wrong ticket context')
        if method == 'ticket.list' and len(result['data']['items']) != min(5, args.tickets):
            raise ValueError('wrong ticket list length')
        if method == 'search.query' and not result['data']['items']:
            raise ValueError('seeded ticket absent from search')
        if method == 'comment.add':
            if not result['meta']['durable'] or not result['data']['comment_id']:
                raise ValueError('comment missing durable acknowledgement')
            revisions.append(int(result['meta']['workspace_revision']))

    outcomes = await asyncio.gather(*(request(wave, index) for wave in range(args.waves)
                                      for index in range(args.clients)), return_exceptions=True)
    elapsed_ms = milliseconds(epoch)
    errors = [repr(outcome) for outcome in outcomes if isinstance(outcome, Exception)]
    return revisions, elapsed_ms, errors


def summarize_trial(samples):
    accepted = [s for s in samples if s.status == 'ok']
    fields = dict(pool_ms=distribution([s.pool_ms for s in accepted]),
                  offer_lag_ms=distribution([s.offer_lag_ms for s in samples]),
                  arrival_to_reply_ms=distribution([s.offer_lag_ms + s.elapsed_ms for s in accepted]),
                  handshake_ms=distribution([s.handshake_ms for s in accepted if s.handshake_ms is not None]),
                  new_connections=sum(s.connect_attempts > 0 for s in accepted))
    return summarize(samples) | fields


async def run(args, report, log):
    report.emit('environment', **(vars(args) | dict(executable=str(args.executable),
                                                   directory=str(args.directory))),
                platform=platform.platform(), cpus=os.cpu_count(), hardware=hardware(),
                python=platform.python_version(),
                executable_sha256=sha256(args.executable.read_bytes()).hexdigest())
    with tempfile.TemporaryDirectory(prefix='wg-native-') as socket_dir:
        address = str(Path(socket_dir) / 'socket')
        rpc = RpcClient(address, args.rpc_timeout, 0, report, 'native-control')
        daemon = Daemon(args, rpc, args.directory, log)
        workspace = 'native-mix'
        project = 'project'
        params = dict(workspace_id=workspace)
        operations = [dict(method='project.create', params=dict(project_id=project, title='Request mix'))]
        for index in range(args.tickets):
            ticket = seed_ticket(index)
            ticket['params']['project_id'] = project
            operations.append(ticket)
        operations.extend(seed_comments(args.tickets, 2))
        trial = Trial(rpc, args, report)
        try:
            await daemon.start()
            await seed(rpc, daemon, workspace, operations, search=True)
            initial = int((await rpc.call('workspace.get', params, record=False))['meta']['workspace_revision'])
            accepted_before = int((await rpc.call('daemon.load', record=False))['data']['accepted_connections'])
            revisions, elapsed_ms, errors = await mixed(trial, workspace, project, args)
            trial.close()
            accepted_after = int((await rpc.call('daemon.load', record=False))['data']['accepted_connections'])
            head = int((await rpc.call('workspace.get', params, record=False))['meta']['workspace_revision'])
        finally:
            trial.close()
            await daemon.stop()
    expected_requests = args.waves * args.clients
    expected_writes = expected_requests // len(METHODS)
    exact_writes = sorted(revisions) == list(range(initial + 1, head + 1)) and len(revisions) == expected_writes
    report.emit('trial', exact_writes=exact_writes, committed=len(revisions),
                success=len(trial.samples) == expected_requests and not errors and exact_writes,
                errors=errors[:10], error_count=len(errors), elapsed_ms=elapsed_ms,
                scheduled_average_rps=args.clients * 1000 / args.period_ms,
                accepted_connections=accepted_after - accepted_before - 1,
                all=summarize_trial(trial.samples),
                methods={method: summarize_trial([s for s in trial.samples if s.method == method])
                         for method in METHODS},
                waves=[summarize_trial([s for s in trial.samples if s.wave == wave])
                       for wave in range(args.waves)])
    return len(trial.samples) == expected_requests and not errors and exact_writes


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('executable', type=Path)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--mode', choices=['fresh', 'fresh-bounded', 'reuse'], required=True)
    parser.add_argument('--clients', type=int, default=500)
    parser.add_argument('--tickets', type=int, default=1000)
    parser.add_argument('--waves', type=int, default=3)
    parser.add_argument('--slots', type=int, default=256)
    parser.add_argument('--period-ms', type=int, default=6000)
    parser.add_argument('--stagger-ms', type=int, default=0)
    parser.add_argument('--connect-retries', type=int, default=20)
    parser.add_argument('--rpc-timeout', type=float, default=120)
    args = parser.parse_args()
    if (not args.directory.is_absolute() or not 1 <= args.clients <= args.tickets <= 10000 or
            not 1 <= args.slots <= 256 or args.waves < 1 or not 0 <= args.stagger_ms < args.period_ms or
            args.connect_retries < 0 or not math.isfinite(args.rpc_timeout) or args.rpc_timeout <= 0):
        parser.error('require absolute output directory and valid population, timing and connection bounds')
    args.executable = args.executable.resolve(strict=True)
    args.directory.mkdir(mode=0o700)
    with ((args.directory / 'measurements.jsonl').open('x') as measurements,
          (args.directory / 'requests.jsonl').open('x') as requests,
          (args.directory / 'daemon.log').open('xb') as log):
        return 0 if asyncio.run(run(args, Report(measurements, requests, None), log)) else 1


if __name__ == '__main__':
    raise SystemExit(main())
