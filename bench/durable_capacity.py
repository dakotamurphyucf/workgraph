"""Measure durable capacity through real socket requests and CLI file transfers.

Run with a candidate binary, a fresh result directory, and one case. Optional
--baseline seeds old receipts with a same-format pre-change executable. The
fixture retains workspace/export/restore files for independent inspection.
"""
import argparse
from contextlib import contextmanager
import hashlib
import json
from pathlib import Path
import platform
import socket
import struct
import subprocess
import threading
import time
import tempfile

MIB = 1024 * 1024
CHUNK = MIB // 4
WORKSPACE = 'capacity'
ACTOR = 'qualifier'


def emit(case, stage, **data):
    print(json.dumps({'case': case, 'stage': stage, **data}, sort_keys=True), flush=True)


def request(path, method, params):
    message = json.dumps(dict(jsonrpc='2.0', workgraph_api='0.7', id='capacity',
                              method=method, params=params), separators=(',', ':')).encode()
    assert 0 < len(message) <= 4 * MIB, (method, len(message))
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
        client.settimeout(180)
        client.connect(str(path))
        client.sendall(struct.pack('>I', len(message)) + message)
        with client.makefile('rb') as stream:
            length, = struct.unpack('>I', stream.read(4))
            return json.loads(stream.read(length))


def disk_usage(root):
    files = [p.stat() for p in root.rglob('*') if p.is_file()]
    return dict(logical_bytes=sum(s.st_size for s in files),
                allocated_bytes=sum(s.st_blocks * 512 for s in files), files=len(files))


def file_identity(path):
    digest = hashlib.sha256()
    size = 0
    with path.open('rb') as source:
        while block := source.read(CHUNK):
            digest.update(block)
            size += len(block)
    return size, digest.hexdigest()


class Fixture:
    def __init__(self, args, root, address, case):
        self.args, self.root, self.address, self.case = args, root, address, case
        self.process = None
        self.log = (root / 'daemon.log').open('ab')
        self.workspace = root / 'workspace'
        self.serial = 0
        self.peak_rss = 0

    def sample_rss(self):
        while not self.stop_sampling.is_set():
            output = subprocess.run(['ps', '-o', 'rss=', '-p', str(self.process.pid)],
                                    text=True, capture_output=True).stdout.strip()
            if output:
                self.peak_rss = max(self.peak_rss, int(output) * 1024)
            self.stop_sampling.wait(0.1)

    @contextmanager
    def measure(self, stage, **extra):
        start = time.monotonic()
        yield
        emit(self.case, stage, elapsed_s=round(time.monotonic() - start, 3),
             daemon_peak_rss_bytes=self.peak_rss, **extra)
        self.peak_rss = 0

    def start(self, exe):
        assert self.process is None
        self.process = subprocess.Popen([str(exe), 'serve', str(self.root / 'registry'), str(self.address), "--history-durability", "durable"],
                                        stdout=self.log, stderr=self.log)
        self.stop_sampling = threading.Event()
        self.sampler = threading.Thread(target=self.sample_rss)
        self.sampler.start()
        deadline = time.monotonic() + 180
        while True:
            assert self.process.poll() is None and time.monotonic() < deadline, self.root
            try:
                return self.ok('initialize', {})
            except (ConnectionError, FileNotFoundError):
                time.sleep(.02)

    def stop(self):
        if self.process is None:
            return
        try:
            if self.process.poll() is None:
                self.ok('daemon.shutdown', {})
                self.process.wait(timeout=20)
        finally:
            if self.process.poll() is None:
                self.process.terminate()
                self.process.wait(timeout=20)
            self.stop_sampling.set()
            self.sampler.join()
            self.process = None

    def launch(self):
        self.start(self.args.baseline or self.args.binary)
        self.admin('workspace.create', workspace_id=WORKSPACE, name='Capacity fixture', root=str(self.workspace))
        first = self.mutation('early-planning', target={'kind': 'workspace'}, body='Preserved earliest planning receipt')
        planning = self.ok('comment.add', first)
        second = self.mutation('early-history', session_id='transcript', title='Preserved earliest history receipt')
        history = self.ok('session.create', second)
        self.early = [('comment.add', first, planning), ('session.create', second, history)]
        if self.args.baseline:
            self.stop()
            self.start(self.args.binary)
            self.assert_receipts()
        self.peak_rss = 0

    def assert_receipts(self):
        for method, params, receipt in self.early:
            assert self.ok(method, params) == receipt, method

    def ok(self, method, params):
        reply = request(self.address, method, params)
        assert 'result' in reply, (method, reply)
        return reply['result']

    def mutation(self, key, **params):
        return dict(workspace_id=WORKSPACE, actor_id=ACTOR, mutation_id=key, **params)

    def admin(self, method, **params):
        self.serial += 1
        return self.ok(method, dict(actor_id=ACTOR, mutation_id=f'admin-{self.serial}', **params))['data']

    def meters(self):
        response = self.ok('workspace.metrics', dict(workspace_id=WORKSPACE, max_bytes='1048576'))
        data = response['data']
        return {row['name']: (int(row['used']), int(row['limit']))
                for row in data['planning_admission'] + data['storage_admission']}

    def assert_boundary(self, meter, used, limit, newest):
        method, params, receipt = newest
        assert self.meters()[meter] == (used, limit), meter
        assert self.ok(method, params) == receipt, method

    def reopen_and_restore(self, validate):
        planning_head = (self.workspace / 'HEAD.json').read_bytes()

        def history_capture():
            return self.ok('session.get', dict(workspace_id=WORKSPACE,
                                               session_id='transcript'))['meta']['history_capture']

        history_head = history_capture()
        self.stop()
        with self.measure('restart'):
            self.start(self.args.binary)
            validate()
            self.assert_receipts()
            assert history_capture() == history_head
        export = self.root / 'export'
        with self.measure('export'):
            job = self.admin('workspace.export', workspace_id=WORKSPACE, destination=str(export))
            deadline = time.monotonic() + 180
            while job['status'] == 'running':
                assert time.monotonic() < deadline, job
                time.sleep(.06)
                job = self.ok('export.get', {'job_id': job['job_id']})['data']
            assert job['status'] == 'completed', job
        with self.measure('verify'):
            assert self.ok('export.verify', {'directory': str(export)})['data']['verified']
        self.admin('workspace.close', workspace_id=WORKSPACE)
        self.admin('workspace.unregister', workspace_id=WORKSPACE)
        restored = self.root / 'restored'
        with self.measure('restore'):
            self.admin('workspace.restore', directory=str(export), root=str(restored))
            self.admin('workspace.open', workspace_id=WORKSPACE)
            validate()
            self.assert_receipts()
            assert history_capture() == history_head
        assert (export / 'portable/HEAD.json').read_bytes() == planning_head
        assert (restored / 'HEAD.json').read_bytes() == planning_head
        portable_history = json.loads((export / 'portable/history/HEAD.json').read_bytes())
        for logical, portable in [('head', 'digest'), ('sequence', 'sequence')]:
            assert history_head[logical] == portable_history[portable]
        emit(self.case, 'heads', planning=json.loads(planning_head)['digest'],
             history=history_head['head'])
        for root in [self.workspace, export, restored]:
            emit(self.case, 'disk', root=root.name, **disk_usage(root))

    def cli(self, *args):
        result = subprocess.run([str(self.args.binary), *map(str, args)], check=False,
                                capture_output=True, text=True, timeout=180)
        assert result.returncode == 0, (args, result.stdout, result.stderr)
        return json.loads(result.stdout)


def resource(f):
    limit = f.args.limit_mib * MIB
    expected_size = (f.args.resource_size_mib or f.args.limit_mib) * MIB
    source = f.root / 'source.bin'
    block = bytes(range(256)) * 1024
    with source.open('wb') as target:
        for _ in range(expected_size // len(block)):
            target.write(block)
    size, digest = file_identity(source)
    assert size == expected_size
    upload = dict(workspace_id=WORKSPACE, actor_id=ACTOR, upload_id='above', digest=digest)
    rejected = request(f.address, 'upload.begin', dict(upload, size_bytes=str(limit + 1)))
    assert rejected['error']['data']['kind'] == 'Invalid_argument', rejected
    assert 'error' not in request(f.address, 'upload.begin', dict(upload, size_bytes=str(limit)))
    assert 'error' not in request(f.address, 'upload.abort', {key: upload[key] for key in ('workspace_id', 'actor_id', 'upload_id')})
    plan = f.root / 'saved-upload.json'
    with f.measure('upload', size_bytes=size, sha256=digest):
        receipt = f.cli('resource', 'upload', f.address, '--workspace-id', WORKSPACE,
                        '--actor-id', ACTOR, '--resource-id', 'asset', '--title', 'One binary resource',
                        '--file', source, '--expected-revision', '0', '--save-request', plan)['result']
        assert receipt['data']['version']['digest'] == digest
        assert receipt['data']['version']['size_bytes'] == str(size)
    source.unlink()
    def validate():
        assert f.cli('retry', f.address, plan)['result'] == receipt
        record = f.ok('resource.get', dict(workspace_id=WORKSPACE, resource_id='asset'))['data']
        assert record['current_version']['digest'] == digest
        assert record['current_version']['size_bytes'] == str(size)
    download = f.root / 'download.bin'
    with f.measure('download'):
        f.cli('resource', 'download', f.address, '--workspace-id', WORKSPACE,
              '--resource-id', 'asset', '--destination', download, '--version', '1')
        assert file_identity(download) == (size, digest)
    f.reopen_and_restore(validate)
    for path in [f.workspace / 'blobs' / digest,
                 f.root / 'export' / 'resources' / (digest + '.bin'),
                 f.root / 'restored' / 'blobs' / digest]:
        assert file_identity(path) == (size, digest), path
    emit(f.case, 'qualified', resources=f.meters()['referenced_resource_bytes'], sha256=digest)


def consume_budget(f, meter, limit, max_size, slope, request_params):
    initial_used, actual_limit = f.meters()[meter]
    assert actual_limit == limit, (meter, actual_limit, limit)
    previous_used, size = initial_used, max_size
    added = 0
    while True:
        method, params = request_params(added, size, False)
        reply = request(f.address, method, params)
        if 'error' in reply:
            details = reply['error']['data']['details']
            if meter == 'planning_transaction_bytes' and details['meter'] == 'planning_payload_bytes':
                # Keep the same prospective transaction, but fit its resolved
                # events so this fixture reaches the independent storage guard.
                size -= int(details['attempted']) - int(details['limit'])
                assert size > 0, reply
                method, params = request_params(added, size, False)
                reply = request(f.address, method, params)
                details = reply['error']['data']['details']
            assert details['meter'] == meter and int(details['used']) == previous_used, reply
            overflow = int(details['attempted']) - limit
            assert overflow > 0, reply
            exact_size = size - (overflow + slope - 1) // slope
            assert exact_size > 0, (meter, details, size)
            # The workspace metadata receipt duplicates content; extend its
            # mutation ID by one byte when the remaining space is odd.
            odd = overflow % slope != 0
            method, params = request_params(
                added, exact_size + (slope == 1 or odd), slope == 2 and not odd)
            just_above = request(f.address, method, params)['error']['data']['details']
            assert just_above['meter'] == meter and int(just_above['attempted']) == limit + 1, just_above
            method, params = request_params(added, exact_size, odd)
            receipt = f.ok(method, params)
            used, _ = f.meters()[meter]
            assert used == limit, (meter, used, limit)
            reject_method, reject = request_params(added + 1, 1, False)
            higher = request(f.address, reject_method, reject)['error']['data']['details']
            assert higher['meter'] == meter and int(higher['used']) == used, higher
            assert f.meters()[meter] == (used, limit)
            emit(f.case, 'boundary', meter=meter, accepted_total=used, rejected_total=int(just_above['attempted']), limit=limit)
            return (method, params, receipt), used
        added += 1
        used, _ = f.meters()[meter]
        assert used > previous_used, (meter, used, previous_used)
        delta, previous_used = used - previous_used, used
        remaining = limit - used
        if added % 25 == 0:
            emit(f.case, 'fill_progress', writes=added, bytes=used)
        if delta <= remaining < delta + 96 * 1024:
            size = max_size // 2
        else:
            size = max_size


def split(total, slots, maximum):
    quotient, remainder = divmod(total, slots)
    for index in range(slots):
        size = quotient + (index < remainder)
        assert size <= maximum
        yield size


def planning_payload(f):
    def params(index, bytes_, _):
        operations = [dict(method='comment.add', params={
            'comment_id': f'comment-{index:05d}-{i:02d}',
            'target': {'kind': 'workspace'}, 'body': 'x' * max(1, size),
        }) for i, size in enumerate(split(bytes_, 32, 65536))]
        return 'transaction.apply', f.mutation(f'planning-{index:05d}', operations=operations)
    meter = 'planning_payload_bytes'
    limit = f.args.limit_mib * MIB
    with f.measure('fill'):
        newest, used = consume_budget(f, meter, limit, 2 * MIB, 1, params)
    f.reopen_and_restore(lambda: f.assert_boundary(meter, used, limit, newest))
    emit(f.case, 'qualified', planning_payload=f.meters()[meter],
         planning_transaction=f.meters()['planning_transaction_bytes'])


def planning_transaction(f):
    def params(index, bytes_, pad_key):
        description, instructions, summary = ('z' * size for size in split(bytes_, 3, 65536))
        key = f'settings-{index:05d}' + ('p' if pad_key else '')
        return 'workspace.update', f.mutation(key, expected_revision=str(index),
                                             description=description, instructions=instructions, summary=summary)
    meter = 'planning_transaction_bytes'
    limit = f.args.limit_mib * MIB
    with f.measure('fill'):
        newest, used = consume_budget(f, meter, limit, 3 * 65536, 2, params)
    f.reopen_and_restore(lambda: f.assert_boundary(meter, used, limit, newest))
    emit(f.case, 'qualified', planning_payload=f.meters()['planning_payload_bytes'],
         planning_transaction=f.meters()[meter])


def history(f):
    def params(index, bytes_, _):
        events = [dict(client_id=f'example-{index:05d}-{i:03d}', role='assistant',
                       kind='message', phase='final', provenance={'qualification': 'y' * size},
                       payload={'kind': 'inline', 'bytes_base64': 'SGVsbG8='})
                  for i, size in enumerate(split(bytes_, 128, 4064))]
        return 'session.append', f.mutation(f'history-{index:05d}', session_id='transcript', events=events)
    meter = 'history_batch_bytes'
    limit = f.args.limit_mib * MIB
    with f.measure('fill'):
        newest, used = consume_budget(f, meter, limit, 128 * 4064, 1, params)
    f.reopen_and_restore(lambda: f.assert_boundary(meter, used, limit, newest))
    emit(f.case, 'qualified', history_batches=f.meters()[meter], history_commits=f.meters()['history_commits'])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path)
    parser.add_argument('directory', type=Path)
    parser.add_argument('case', choices=['resource', 'planning-payload', 'planning-transaction', 'history'])
    parser.add_argument('--baseline', type=Path)
    parser.add_argument('--limit-mib', type=int, help='Expected candidate ceiling for this case.')
    parser.add_argument('--resource-size-mib', type=int, help='Exercise a smaller unsplit resource.')
    args = parser.parse_args()
    if args.limit_mib is None:
        args.limit_mib = {'resource': 512, 'planning-payload': 256,
                          'planning-transaction': 512, 'history': 256}[args.case]
    if args.limit_mib < 1:
        parser.error('--limit-mib must be positive')
    if args.resource_size_mib is not None and (
            args.case != 'resource' or not 1 <= args.resource_size_mib <= args.limit_mib):
        parser.error('--resource-size-mib is resource-only and must fit the expected limit')
    args.binary = args.binary.resolve(strict=True)
    args.baseline = args.baseline.resolve(strict=True) if args.baseline else None
    root = args.directory.resolve()
    root.mkdir(mode=0o700)
    emit(args.case, 'environment', host=platform.platform(), daemon_sha256=file_identity(args.binary)[1],
         baseline_sha256=file_identity(args.baseline)[1] if args.baseline else None)
    with tempfile.TemporaryDirectory(prefix='wg-cap-', dir='/tmp') as temporary:
        f = Fixture(args, root, Path(temporary) / 's', args.case)
        try:
            f.launch()
            {'resource': resource, 'planning-payload': planning_payload,
             'planning-transaction': planning_transaction, 'history': history}[args.case](f)
        finally:
            f.stop()
            f.log.close()


if __name__ == '__main__':
    main()
