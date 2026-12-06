"""Actual cached health, authoritative upload refusal, export and selected rollover."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from daemon_ready import is_listening

BINARY = Path(sys.argv.pop(1)).resolve()
RECIPE = Path(sys.argv.pop(1)).resolve()


class CapacityTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix='wg-capacity-', dir='/tmp')
        self.root = Path(self.temporary.name)
        self.socket = self.root / 'socket'
        self.log = (self.root / 'daemon.log').open('w+')
        self.start_daemon('durable')
        self.sequence = 0

    def start_daemon(self, durability):
        self.daemon = subprocess.Popen([str(BINARY), 'serve', str(self.root / 'registry'), str(self.socket),
                                        '--history-durability', durability],
                                       stdout=self.log, stderr=subprocess.STDOUT)
        deadline = time.monotonic() + 10
        while not is_listening(self.socket):
            if self.daemon.poll() is not None or time.monotonic() >= deadline:
                self.log.seek(0)
                self.fail(self.log.read())
            time.sleep(.01)

    def tearDown(self):
        if self.daemon.poll() is None:
            self.daemon.terminate()
            self.daemon.wait(timeout=10)
        self.log.close()
        self.temporary.cleanup()

    def call(self, method, params, *, failure=False):
        # Legal Unicode payloads can exceed Linux's per-argument limit after
        # JSON escaping. Keep the full boundary fixture and use file input.
        with tempfile.NamedTemporaryFile(mode='w', encoding='utf-8', dir=self.root,
                                         suffix='.json') as parameters:
            json.dump(params, parameters)
            parameters.flush()
            result = subprocess.run([str(BINARY), 'request', str(self.socket), method,
                                     '--params-file', parameters.name],
                                    capture_output=True, text=True, timeout=15)
        if failure:
            self.assertEqual(result.returncode, 1, result.stdout)
            return json.loads(result.stdout)['error']['data']
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return json.loads(result.stdout)['result']

    def write(self, method, workspace='predecessor', **params):
        self.sequence += 1
        params = {'workspace_id': workspace, 'actor_id': 'operator', **params}
        if not method.startswith('upload.'):
            params['mutation_id'] = 'write-' + str(self.sequence)
        return self.call(method, params)

    def create(self, workspace='predecessor'):
        return self.write('workspace.create', workspace, name=workspace, root=str(self.root / workspace))

    def health(self, workspace='predecessor'):
        return next(row for row in self.call('daemon.health', {})['data']['workspaces'] if row['workspace_id'] == workspace)

    def wait_for_retention(self, job_id=None):
        deadline = time.monotonic() + 25
        while True:
            job = self.call('workspace.retention_status', {'workspace_id': 'predecessor'})['data']['job']
            if job and (job_id is None or job['id'] == job_id) and job['phase'] != 'queued':
                self.assertEqual(job['phase'], 'completed', job)
                return job
            self.assertLess(time.monotonic(), deadline, job)
            time.sleep(.05)

    def test_bands_refusal_cached_health_and_export(self):
        self.create()
        self.write('ticket.create', ticket_id='task', title='Task')
        workspace = self.root / 'predecessor'
        original = workspace / 'HEAD.json'
        hidden = workspace / 'temporarily-hidden-head'
        original.rename(hidden)
        try:
            # Health is a last-committed advisory capture, not a disk integrity probe.
            self.assertIsNotNone(self.health()['capacity'])
        finally:
            hidden.rename(original)
        for index in range(8):
            self.write('upload.begin', upload_id='upload-' + str(index), size_bytes='1', digest=hashlib.sha256(b'x').hexdigest())
            if index in {3, 6, 7}:
                summary = self.health()['capacity']
                self.assertEqual(summary['highest_severity'], {3: 'notice', 6: 'warning', 7: 'critical'}[index])
                self.assertEqual(len(summary['meters']), 3)
                self.assertEqual(summary['omitted_meters'], '12')
                meter = next(row for row in summary['meters'] if row['name'] == 'active_uploads')
                self.assertEqual(meter['lifetime'], 'temporary')
        before = self.call('workspace.metrics', {'workspace_id': 'predecessor', 'max_bytes': '8192'})['data']
        rejected = self.call('upload.begin', {'workspace_id': 'predecessor', 'actor_id': 'operator',
                             'upload_id': 'ninth', 'size_bytes': '1', 'digest': hashlib.sha256(b'x').hexdigest()}, failure=True)
        self.assertIn('details', rejected, rejected)
        details = rejected['details']
        self.assertEqual(details['type'], 'capacity')
        self.assertEqual((details['meter'], details['used'], details['attempted'], details['limit']),
                         ('active_uploads', '8', '9', '8'))
        self.assertIn('temporary-upload-occupancy', details['operator_action'])
        after = self.call('workspace.metrics', {'workspace_id': 'predecessor', 'max_bytes': '8192'})['data']
        # Wall-clock observation time may advance; authoritative counters must not.
        for capture in [before, after]:
            capture.pop('observed_unix_ms')
            for status in capture['statuses']:
                status.pop('elapsed_ms')
        self.assertEqual(after, before)
        export = self.write('workspace.export', destination=str(self.root / 'export'))['data']
        deadline = time.monotonic() + 10
        while self.call('export.get', {'job_id': export['job_id']})['data']['status'] != 'completed':
            self.assertLess(time.monotonic(), deadline)
            time.sleep(.02)
        self.assertEqual(self.call('export.verify', {'directory': str(self.root / 'export')})['data']['workspace_id'], 'predecessor')
        self.write('upload.abort', upload_id='upload-0')
        self.assertEqual(self.health()['capacity']['highest_severity'], 'warning')
        self.create('bytes')
        for index in range(4):
            self.write('upload.begin', 'bytes', upload_id='large-' + str(index), size_bytes=str(128 * 1024 * 1024),
                       digest=hashlib.sha256(b'x').hexdigest())
        rejected = self.call('upload.begin', {'workspace_id': 'bytes', 'actor_id': 'operator', 'upload_id': 'extra',
                                             'size_bytes': '1', 'digest': hashlib.sha256(b'x').hexdigest()}, failure=True)
        self.assertEqual(rejected['details']['meter'], 'reserved_upload_bytes')
        self.assertEqual(rejected['details']['attempted'], str(512 * 1024 * 1024 + 1))

    def test_workspace_profile_replays_over_quota_and_survives_restore(self):
        workspace = self.root / 'predecessor'
        profile_file = self.root / 'capacity.json'
        identity = {'workspace_id': 'predecessor', 'actor_id': 'operator'}

        def capacity(*args, failure=None):
            result = subprocess.run([str(BINARY), 'capacity', *args], capture_output=True,
                                    text=True, timeout=10)
            value = json.loads(result.stdout)
            if failure:
                self.assertEqual(result.returncode, 1, value)
                self.assertEqual(value['error']['data']['kind'], failure, value)
            else:
                self.assertEqual(result.returncode, 0, value)
            return value

        def set_profile(root=workspace, failure=None):
            profile_file.write_text(json.dumps(profile))
            return capacity('set', '--root', str(root), '--profile', str(profile_file),
                            failure=failure)

        def metrics():
            value = self.call('workspace.metrics', {'workspace_id': 'predecessor'})['data']
            return value, {meter['name']: meter for meter in
                           value['planning_admission'] + value['storage_admission']}

        def rejected(method, meter, used, limit, attempted=None, **params):
            error = self.call(method, {**identity, 'mutation_id': 'refused-' + meter,
                                      **params}, failure=True)
            details = error['details']
            self.assertEqual((details['type'], details['meter'], details['used'], details['limit']),
                             ('capacity', meter, str(used), str(limit)))
            self.assertGreater(int(details['attempted']), int(used))
            if attempted is not None:
                self.assertEqual(int(details['attempted']), attempted)

        def event(client_id):
            return {'client_id': client_id, 'role': 'user', 'kind': 'message',
                    'phase': 'completed', 'provenance': {},
                    'payload': {'kind': 'inline', 'bytes_base64': 'ZXZlbnQ='}}

        self.create()
        self.create('independent')
        self.write('ticket.create', ticket_id='a', title='A')
        self.write('ticket.create', ticket_id='b', title='B')
        self.write('session.create', session_id='s1', title='First')
        self.write('session.create', session_id='s2', title='Second')
        original = {**identity, 'mutation_id': 'seed', 'session_id': 's1',
                    'events': [event('first'), event('second')]}
        receipt = self.call('session.append', original)
        self.assertEqual(receipt['data']['through'], '2')
        profile = capacity('defaults')
        self.assertEqual(capacity('show', '--root', str(workspace)), profile)
        profile['limits'].update(tickets='1', history_commits='4', session_sequence='1')
        set_profile(failure='Conflict')
        self.write('workspace.close')
        self.assertEqual(set_profile(), profile)
        self.write('workspace.open')
        self.assertEqual(capacity('show', '--root', str(workspace)), profile)
        value, meters = metrics()
        self.assertEqual(value['history_commits'], '3')
        for name in ['tickets', 'session_sequence']:
            self.assertEqual((meters[name]['used'], meters[name]['limit'],
                              meters[name]['remaining'], meters[name]['percent_used']),
                             ('2', '1', '0', '100'))
        self.assertEqual(self.call('session.append', original), receipt)
        self.write('ticket.update', ticket_id='a', expected_revision='1', title='Still editable')
        rejected('ticket.create', 'tickets', 2, 1, ticket_id='c', title='C')
        too_many = [event('third'), event('fourth'), event('third')]
        for durable_mode in [True, False]:
            if not durable_mode:
                self.call('daemon.shutdown', {})
                self.assertEqual(self.daemon.wait(timeout=10), 0)
                self.start_daemon('buffered')
            rejected('session.append', 'session_sequence', 2, 1, session_id='s1',
                     events=too_many, attempted=4)
        self.call('daemon.shutdown', {})
        self.assertEqual(self.daemon.wait(timeout=10), 0)
        self.start_daemon('durable')
        other = self.write('session.append', session_id='s2', events=[event('first')])
        self.assertEqual(other['data']['through'], '1')
        rejected('session.create', 'history_commits', 4, 4, session_id='s3', title='Third')
        self.write('session.archive', session_id='s1')
        self.assertEqual(metrics()[0]['history_commits'], '5')
        self.assertEqual(capacity('show', '--root', str(self.root / 'independent')),
                         capacity('defaults'))

        self.write('workspace.close')
        profile['limits'].update(history_commits='20', history_batch_bytes='1')
        set_profile()
        self.write('workspace.open')
        value, meters = metrics()
        self.assertEqual(value['history_commits'], '5')
        byte_meter = meters['history_batch_bytes']
        self.assertGreater(int(byte_meter['used']), 1)
        rejected('session.create', 'history_batch_bytes', int(byte_meter['used']), 1,
                 session_id='s3', title='Third')
        export_dir = self.root / 'profile-export'
        job = self.write('workspace.export', destination=str(export_dir))['data']
        deadline = time.monotonic() + 10
        while True:
            status = self.call('export.get', {'job_id': job['job_id']})['data']['status']
            if status == 'completed':
                break
            self.assertNotIn(status, ['failed', 'canceled'])
            self.assertLess(time.monotonic(), deadline)
            time.sleep(.01)
        self.assertTrue(self.call('export.verify', {'directory': str(export_dir)})['data']['verified'])
        self.write('workspace.close')
        self.write('workspace.unregister')
        restored = self.root / 'restored'
        self.call('workspace.restore', {'actor_id': 'operator', 'mutation_id': 'restore-profile',
                  'directory': str(export_dir), 'root': str(restored)})
        self.assertEqual(capacity('show', '--root', str(restored)), profile)
        self.write('workspace.open')
        self.assertEqual(self.call('session.append', original), receipt)
        self.assertEqual(metrics()[0]['history_commits'], '5')
        self.write('workspace.close')
        profile['limits'].update(tickets='3', session_sequence='2', history_batch_bytes='100000')
        set_profile(restored)
        self.write('workspace.open')
        self.write('ticket.create', ticket_id='c', title='C')
        new = self.write('session.append', session_id='s2', events=[event('second')])
        self.assertEqual(new['data']['through'], '2')
        self.assertEqual(metrics()[0]['history_commits'], '6')

    def test_retention_resumes_queued_job_and_preserves_pins_and_receipts(self):
        self.create()
        destination = self.root / 'cold'
        destination.mkdir()
        scope = {'workspace_id': 'predecessor'}
        mutation = {**scope, 'actor_id': 'operator'}

        def read(method, **params):
            return self.call(method, {**scope, **params})

        def old_event(client_id, encoded):
            text = {'kind': 'inline', 'bytes_base64': encoded}
            return {'client_id': client_id, 'role': 'user', 'kind': 'message', 'phase': 'completed',
                    'provenance': {}, 'payload': text, 'searchable_text': text}

        def done_ticket(ticket):
            self.write('ticket.create', ticket_id=ticket, title=ticket)
            started = self.write('ticket.start', ticket_id=ticket, expected_revision='1')['data']
            self.write('ticket.finish', ticket_id=ticket, token=started['token'], evidence='done')

        done_ticket('terminal')
        done_ticket('linked')
        done_ticket('pinned-ticket')
        for session in ['closed', 'pinned', 'active']:
            params = {'scopes': [{'kind': 'ticket', 'id': 'linked'}]} if session == 'active' else {}
            self.write('session.create', session_id=session, title=session, **params)
        shared = old_event('shared', 'c2hhcmVk')
        original = {**mutation, 'mutation_id': 'historical-append', 'session_id': 'closed',
                    'events': [shared, old_event('unique', 'Y29sZCB1bmlxdWU=')]}
        receipt = self.call('session.append', original)
        cold_ref = receipt['data']['events'][1]
        active = self.write('session.append', session_id='active', events=[shared])['data']['events'][0]
        self.write('session.archive', session_id='closed')
        self.write('session.archive', session_id='pinned')
        history_head = read('history.get', event_ref=cold_ref)['meta']['history_capture']['head']
        policy = {'enabled': True, 'destination': str(destination), 'min_age_days': '0',
                  'high_percent': '99', 'low_percent': '90', 'max_items': '8',
                  'max_bytes': '1048576', 'reserve_bytes': '9223372036854775807',
                  'pinned_sessions': ['pinned'], 'pinned_tickets': ['pinned-ticket']}
        configure = {**mutation, 'mutation_id': 'reserve', 'policy': policy}
        configured = self.call('workspace.retention_configure', configure)
        self.assertEqual(self.call('workspace.retention_configure', configure), configured)
        self.assertEqual(read('workspace.retention_preview')['data']['status'], 'insufficient_space')
        refused = self.write('workspace.retention_run')['data']
        self.assertEqual(self.wait_for_retention(refused['id'])['result']['status'], 'insufficient_space')
        self.assertFalse((destination / 'workgraph-predecessor').exists())
        policy['reserve_bytes'] = '0'
        self.write('workspace.retention_configure', policy=policy)
        preview = read('workspace.retention_preview')['data']
        self.assertEqual(preview['status'], 'ready', preview)
        self.assertEqual(preview['selected_sessions'], ['closed'])
        self.assertEqual(preview['selected_tickets'], ['terminal'])
        self.assertEqual(preview['history_candidates']['exclusions']['pinned_session'], '1')
        self.assertEqual(preview['ticket_candidates']['exclusions']['active_session'], '1')
        self.assertEqual(preview['ticket_candidates']['exclusions']['pinned_ticket'], '1')

        # Start immediately after a fresh daemon launch. The maintenance timer
        # cannot run in the previous daemon after this process is killed.
        self.call('daemon.shutdown', {})
        self.assertEqual(self.daemon.wait(timeout=10), 0)
        self.start_daemon('durable')
        request = {**mutation, 'mutation_id': 'archive-old'}
        queued = self.call('workspace.retention_run', request)
        job_id = queued['data']['id']
        self.assertEqual(read('workspace.retention_status')['data']['job']['phase'], 'queued')
        self.daemon.kill()
        self.daemon.wait(timeout=10)
        self.start_daemon('durable')
        finished = self.wait_for_retention(job_id)
        self.assertFalse(finished['automatic'])
        self.assertEqual(finished['result']['history']['sessions'], '1')
        self.assertEqual(finished['result']['tickets']['archived_tickets'], '1')
        self.assertEqual(self.call('workspace.retention_run', request), queued)
        self.assertEqual(self.call('session.append', original), receipt)

        def history_occupancy():
            metrics = read('workspace.metrics')['data']
            hot = next(m for m in metrics['storage_admission'] if m['name'] == 'history_commits')
            return metrics['history_commits'], hot['used']

        self.assertEqual(history_occupancy(), ('7', '4'))
        self.assertEqual(read('history.payload', event_ref=cold_ref, head=history_head)['data']['bytes_base64'],
                         'Y29sZCB1bmlxdWU=')
        self.assertEqual(read('history.search', text='cold unique')['data']['items'], [])
        cold_search = read('history.search', text='cold unique', include_cold=True)['data']['items']
        self.assertEqual([item['event_ref'] for item in cold_search], [cold_ref])
        read('workspace.ticket_archive', ticket_id='terminal')
        for ticket in ['linked', 'pinned-ticket']:
            no_archive = self.call('workspace.ticket_archive', {**scope, 'ticket_id': ticket}, failure=True)
            self.assertEqual(no_archive['kind'], 'Not_found')

        disabled = self.write('workspace.retention_configure', policy={'enabled': False})['data']['policy']
        self.assertFalse(disabled['enabled'])
        self.assertEqual(disabled['destination'], str(destination.resolve()))
        alternate = self.root / 'alternate-archive'
        alternate.mkdir()
        for index, replacement in enumerate([None, str(alternate)]):
            changed = self.call('workspace.retention_configure', {
                **mutation, 'mutation_id': f'move-archive-{index}',
                'policy': {'enabled': False, 'destination': replacement},
            }, failure=True)
            self.assertEqual(changed['kind'], 'Conflict')
            self.assertIn('cold data', changed['message'])
        self.assertEqual(read('workspace.retention_status')['data']['policy'], disabled)
        self.assertEqual(read('history.payload', event_ref=cold_ref, head=history_head)['data']['bytes_base64'],
                         'Y29sZCB1bmlxdWU=')
        read('workspace.ticket_archive', ticket_id='terminal')
        overlap = self.call('workspace.create', {
            **mutation, 'workspace_id': 'overlap', 'mutation_id': 'overlap-archive',
            'name': 'Overlap', 'root': str(destination / 'overlap'),
        }, failure=True)
        self.assertEqual(overlap['kind'], 'Conflict')
        self.create('shares-archive')
        shared_policy = self.write('workspace.retention_configure', 'shares-archive',
                                   policy={'enabled': True, 'destination': str(destination)})['data']['policy']
        self.assertEqual(shared_policy['destination'], disabled['destination'])

        unavailable = self.root / 'archive-unmounted'
        destination.rename(unavailable)
        try:
            self.write('workspace.close')
            self.write('workspace.open')
            read('ticket.context', ticket_id='linked')
            self.assertEqual(read('history.payload', event_ref=active)['data']['bytes_base64'], 'c2hhcmVk')
            cold = self.call('history.payload', {**scope, 'event_ref': cold_ref}, failure=True)
            self.assertEqual(cold['kind'], 'Storage_unavailable')
            cold_ticket = self.call('workspace.ticket_archive', {**scope, 'ticket_id': 'terminal'}, failure=True)
            self.assertEqual(cold_ticket['kind'], 'Storage_unavailable')
        finally:
            unavailable.rename(destination)

        export = self.root / 'cold-export'
        job = self.write('workspace.export', destination=str(export))['data']
        deadline = time.monotonic() + 15
        while True:
            status = self.call('export.get', {'job_id': job['job_id']})['data']['status']
            if status == 'completed':
                break
            self.assertNotIn(status, ['failed', 'canceled'])
            self.assertLess(time.monotonic(), deadline)
            time.sleep(.01)
        self.assertTrue(self.call('export.verify', {'directory': str(export)})['data']['verified'])
        self.write('workspace.close')
        self.write('workspace.unregister')
        self.call('workspace.restore', {'actor_id': 'operator', 'mutation_id': 'restore-cold',
                  'directory': str(export), 'root': str(self.root / 'restored-cold')})
        destination.rename(unavailable)
        try:
            self.write('workspace.open')
            self.assertEqual(history_occupancy(), ('7', '7'))
            self.assertEqual(read('history.payload', event_ref=cold_ref, head=history_head)['data']['bytes_base64'],
                             'Y29sZCB1bmlxdWU=')
            self.assertEqual(self.call('session.append', original), receipt)
            read('ticket.context', ticket_id='terminal')
        finally:
            unavailable.rename(destination)

    def test_retention_automatically_releases_hot_history_at_watermark(self):
        self.create()
        workspace = self.root / 'predecessor'
        scope = {'workspace_id': 'predecessor'}
        self.write('workspace.close')
        def cli(*args):
            return json.loads(subprocess.run([str(BINARY), 'capacity', *args], check=True,
                                             stdout=subprocess.PIPE, text=True, timeout=10).stdout)
        profile = cli('defaults')
        profile['limits']['history_commits'] = '5'
        path = self.root / 'retention-capacity.json'
        path.write_text(json.dumps(profile))
        cli('set', '--root', str(workspace), '--profile', str(path))
        self.write('workspace.open')
        destination = self.root / 'cold'
        destination.mkdir()
        self.write('workspace.retention_configure', policy={'enabled': True, 'destination': str(destination),
                   'min_age_days': '0', 'high_percent': '60', 'low_percent': '40', 'reserve_bytes': '0'})
        self.write('session.create', session_id='closed', title='Old')
        self.write('session.append', session_id='closed', events=[{
            'client_id': 'event', 'role': 'user', 'kind': 'message', 'phase': 'completed',
            'payload': {'kind': 'inline', 'bytes_base64': 'ZXZlbnQ='}}])
        self.assertIsNone(self.call('workspace.retention_status', scope)['data']['job'])
        self.write('session.archive', session_id='closed')
        job = self.wait_for_retention()
        self.assertTrue(job['automatic'])
        self.assertEqual(job['result']['history']['sessions'], '1')
        metrics = self.call('workspace.metrics', scope)['data']
        hot = next(m for m in metrics['storage_admission'] if m['name'] == 'history_commits')
        self.assertEqual((metrics['history_commits'], hot['used'], hot['limit']), ('3', '0', '5'))
        self.write('session.create', session_id='live', title='Live')
        fresh = self.call('workspace.metrics', scope)['data']
        self.assertEqual(fresh['history_commits'], '4')
        clearing = self.call('workspace.retention_configure', {
            **scope, 'actor_id': 'operator', 'mutation_id': 'clear-history-archive',
            'policy': {'enabled': False, 'destination': None},
        }, failure=True)
        self.assertEqual(clearing['kind'], 'Conflict')

    def test_selected_rollover_preserves_context_without_inherited_authority(self):
        self.create()
        self.write('project.create', project_id='project', title='Project', description='Shared instructions')
        self.write('ticket.create', ticket_id='parent', project_id='project', title='Parent')
        self.write('ticket.create', ticket_id='child', project_id='project', parent_ticket_id='parent', title='Child', description='Recoverable task')
        self.write('ticket.create', ticket_id='outside', project_id='project', title='Historical dependency')
        claim = self.write('ticket.claim', ticket_id='child')['data']
        self.write('dependency.add', ticket_id='child', prerequisite_id='parent')
        self.write('dependency.add', ticket_id='parent', prerequisite_id='outside')
        publication = self.write('resource.put_text', resource_id='notes', expected_revision='0', title='Notes',
                                 text='Exact resource bytes', filename='notes.txt', mime_type='text/plain')['data']
        self.write('resource.link', resource_id='notes', expected_revision=publication['revision'], target={'kind': 'ticket', 'id': 'child'})
        self.write('fact.put', scope={'kind': 'workspace'}, key='decision', expected_revision='0', value={'choice': 'keep'})
        self.write('fact.put', scope={'kind': 'ticket', 'id': 'child'}, key='next', expected_revision='0', value='Continue here')
        evidence = 'é' * 32768  # Exact valid 65536 UTF-8 byte boundary; no prefix may be added.
        self.write('handoff.set', ticket_id='child', expected_revision='0', token=claim['token'], summary='Work in progress',
                   next_steps='Review retained notes', evidence=evidence, objective='Finish child', resource_ids=['notes'])
        # Export active run/attempt and a genuinely approved current submission.
        self.write('run.register', target_run_id='run', objective='Review source work')
        schema = self.write('resource.put_text', resource_id='schema', expected_revision='0', title='Schema', text='{}')['data']
        self.write('contract.put', contract_id='contract', expected_revision='0', schema_version='1',
                   schema={'resource_id': 'schema', 'revision': schema['version']['revision'], 'digest': schema['version']['digest']},
                   required_inputs=[], required_outputs=[])
        self.write('ticket.create', ticket_id='reviewed', title='Approved predecessor work')
        self.write('ticket.start', ticket_id='reviewed', run_id='run', attempt_id='attempt')
        self.write('review.policy.put', ticket_id='reviewed', expected_revision='0', enabled=True,
                   reviewers=[], separate_actor=False, validators=[])
        manifest = {'manifest_id': 'manifest', 'revision': '1'}
        self.write('manifest.publish', manifest_id='manifest', expected_revision='0', schema_version='1',
                   attempt_id='attempt', ticket_id='reviewed', run_id='run',
                   contract={'contract_id': 'contract', 'revision': '1'}, inputs=[], outputs=[])
        self.write('review.submit', ticket_id='reviewed', expected_revision='0', manifest=manifest, run_id='run')
        self.write('review.accept', ticket_id='reviewed', expected_revision='1', run_id='run')
        self.assertTrue(self.call('review.gate', {'workspace_id': 'predecessor', 'ticket_id': 'reviewed'})['data']['allowed'])
        selection = self.root / 'selection.json'
        selection.write_text(json.dumps({'tickets': ['parent', 'child', 'reviewed'], 'resources': ['notes'], 'handoffs': ['child'],
                                        'facts': [{'scope': {'kind': 'workspace'}, 'key': 'decision'},
                                                  {'scope': {'kind': 'ticket', 'id': 'child'}, 'key': 'next'}]}))
        command = [sys.executable, str(RECIPE), '--binary', str(BINARY), '--socket', str(self.socket),
                   '--actor', 'operator', '--predecessor', 'predecessor', '--successor', 'successor',
                   '--successor-root', str(self.root / 'successor'), '--export-directory', str(self.root / 'rollover-export'),
                   '--state-directory', str(self.root / 'rollover-private'), '--selection', str(selection), '--writers-quiesced']
        result = subprocess.run(command, capture_output=True, text=True, timeout=90)
        self.assertEqual(result.returncode, 0, result.stderr)
        outcome = json.loads(result.stdout)
        mapping = outcome['id_mapping']
        child, parent = mapping['ticket']['child'], mapping['ticket']['parent']
        current = self.call('ticket.context', {'workspace_id': 'successor', 'ticket_id': child, 'max_bytes': '1048576'})['data']
        self.assertIsNone(current['ticket']['claim'])
        self.assertEqual(current['attempts']['items'], [])
        self.assertEqual(current['ticket']['parent_ticket_id'], parent)
        self.assertEqual(current['ticket']['prerequisite_ticket_ids'], [parent])
        self.assertIsNotNone(current['ticket']['hold'])
        self.assertEqual(current['handoff']['evidence'], evidence)
        reviewed = self.call('ticket.context', {'workspace_id': 'successor', 'ticket_id': mapping['ticket']['reviewed']})['data']
        self.assertIsNone(reviewed['ticket']['claim'])
        self.assertEqual(reviewed['attempts']['items'], [])
        self.assertEqual(self.call('run.list', {'workspace_id': 'successor'})['data']['items'], [])
        missing = self.call('review.submission.get', {'workspace_id': 'successor', 'ticket_id': mapping['ticket']['reviewed']}, failure=True)
        self.assertEqual(missing['kind'], 'Not_found')
        value = self.call('fact.get', {'workspace_id': 'successor', 'scope': {'kind': 'ticket', 'id': child}, 'key': 'next'})['data']
        self.assertEqual(value['value'], 'Continue here')
        recovered = self.call('resource.read', {'workspace_id': 'successor', 'resource_id': mapping['resource']['notes']})['data']
        self.assertEqual(recovered['text'], 'Exact resource bytes')
        record = json.loads((self.root / 'rollover-private' / 'mapping.json').read_text())
        self.assertEqual(record['predecessor']['workspace_id'], 'predecessor')
        self.assertEqual(len(record['predecessor']['export_manifest_sha256']), 64)
        self.assertIn('satisfied_gates', record['omitted']['authority'])
        self.assertIn('no successor completion or approval', record['handoffs'][0]['treatment'])
        self.assertIn({'ticket': 'parent', 'kind': 'prerequisite', 'target': 'outside'}, record['omitted']['graph_edges'])
        self.assertFalse(self.health()['open'])
        # Repeating the same intent replays saved writes rather than creating copies.
        repeated = subprocess.run(command, capture_output=True, text=True, timeout=90)
        self.assertEqual(repeated.returncode, 0, repeated.stderr)
        self.assertEqual(json.loads(repeated.stdout)['id_mapping'], mapping)
        # Historical source remains explicitly reopenable, with its original claim.
        self.write('workspace.open')
        historical = self.call('ticket.context', {'workspace_id': 'predecessor', 'ticket_id': 'child', 'max_bytes': '1048576'})['data']
        self.assertEqual(historical['ticket']['claim']['token'], claim['token'])
        self.assertTrue(self.call('review.gate', {'workspace_id': 'predecessor', 'ticket_id': 'reviewed'})['data']['allowed'])


if __name__ == '__main__':
    unittest.main()
