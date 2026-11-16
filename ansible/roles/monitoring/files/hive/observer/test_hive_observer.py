import contextlib
from datetime import datetime, timezone
import io
import json
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import unittest
from unittest.mock import MagicMock, patch

import hive_observer as h


def payload():
    def command(out):
        return {'rc': 0, 'reason': 'completed', 'out': out}
    return {'schema': 1,
            'ping': command('Slurmctld(primary) at slurm is UP\n'),
            'nodes': command('hive-as-11-2-34|mixed-|51/13/0/64\nhive-as-11-2-35|idle|0/64/0/64\n'),
            'storage': command(json.dumps({'size': 1000, 'used': 600, 'available': 350})),
            'quota': command('header\nTENANT: abc-123  LOGICAL_DISK_SPACE  1000 bytes  600 bytes (60%)\n')}


def stamp(month=10, day=22):
    return datetime(2026, month, day, tzinfo=timezone.utc).timestamp()


class ObserverTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.directory = Path(self.tmp.name)
        self.db = h.open_archive(self.directory)
        self.addCleanup(self.tmp.cleanup)
        self.addCleanup(self.db.close)

    def test_report_summarizes_archived_latency_without_inventing_missing_samples(self):
        for offset, duration in [(0, 1.0), (300, 8.0), (600, None)]:
            sample = h.interpret(payload(), stamp() + offset)
            if duration is not None:
                sample['checks']['storage']['duration_seconds'] = duration
            h.archive(self.db, sample)
        result = h.summarize(self.db, stamp(), stamp() + 900)
        self.assertEqual(result['latency_seconds']['storage'], {
            'samples': 2, 'mean': 4.5, 'maximum': 8.0, 'p95_nearest_rank': 8.0})
        self.assertNotIn('quota', result['latency_seconds'])

    def test_success_and_state_flags(self):
        sample = h.interpret(payload(), stamp())
        self.assertTrue(all(v['result'] == 'success' for v in sample['checks'].values()))
        self.assertEqual(sample['nodes'], {'mixed-': 1, 'idle': 1})
        self.assertEqual(sample['values']['quota_used_bytes'], 600)

    def test_partial_failure_keeps_other_measurements(self):
        source = payload()
        source['storage'] = dict(rc=None, reason='timeout', out='')
        sample = h.interpret(source, stamp())
        self.assertEqual(sample['checks']['storage']['result'], 'failure')
        self.assertEqual(sample['checks']['quota']['result'], 'success')
        self.assertNotIn('storage_used_bytes', sample['values'])
        h.archive(self.db, sample)
        text = h.metrics(sample, self.db)
        self.assertNotIn(h.PREFIX + 'storage_used_bytes', text)
        self.assertIn('check_success{cluster="hive",check="storage"} 0', text)

    def test_malformed_or_ambiguous_quota_is_unknown(self):
        for output in ['No effective quotas', 'TENANT: abc LOGICAL_DISK_SPACE 1 TB 5 GB (30%)',
                       payload()['quota']['out'] * 2, 'TENANT: abc LOGICAL_DISK_SPACE 0 bytes 50 bytes (0%)']:
            source = payload()
            source['quota']['out'] = output
            sample = h.interpret(source, stamp())
            self.assertEqual(sample['checks']['quota']['result'], 'unknown')
            self.assertNotIn('quota_used_bytes', sample['values'])

    def test_overquota_and_percent_not_used_for_bytes(self):
        self.assertEqual(h.parse_quota('TENANT: abc LOGICAL_DISK_SPACE 10 bytes 12 bytes (1%)')['quota_used_bytes'], 12)

    def test_invalid_storage_and_scheduler_inputs(self):
        for raw in ['null', '{"size":100,"used":80,"available":40}', '{"size":true,"used":0,"available":0}']:
            with self.assertRaises((ValueError, TypeError)):
                h.parse_storage(raw)
        for raw in ['', 'hive-as-1|idle|0/2/0/2\nhive-as-1|idle|0/2/0/2', 'hive-a|bad"label|0/1/0/1']:
            with self.assertRaises(ValueError):
                h.parse_nodes(raw)

    def test_ssh_failure_observes_transport_only(self):
        with patch.object(h.subprocess, 'run', return_value=subprocess.CompletedProcess([], 255, '', '')):
            sample = h.collect(Path('/wrapper'), Path('/probe'))
        self.assertEqual(sample['checks']['ssh']['result'], 'failure')
        for c in ('scheduler', 'storage', 'quota'):
            self.assertEqual(sample['checks'][c]['result'], 'unknown')
        self.assertEqual(sample['values'], {})

    def test_timeout_bounded_and_no_direct_local_slurm(self):
        with patch.object(h.subprocess, 'run', side_effect=subprocess.TimeoutExpired([], 45)) as run:
            sample = h.collect(Path('/wrapper'), Path('/probe'))
        self.assertEqual(sample['checks']['ssh']['reason'], 'transport_timeout')
        self.assertEqual(run.call_args.kwargs['timeout'], 45)
        self.assertIn('--exec', run.call_args.args[0])
        self.assertIn('hive', run.call_args.args[0])

    def test_transport_banner_and_response(self):
        result = subprocess.CompletedProcess([], 0, 'login banner\nHIVE_OBSERVER_JSON=' + json.dumps(payload()) + '\n', '')
        with patch.object(h.subprocess, 'run', return_value=result):
            sample = h.collect(Path('/wrapper'), Path('/probe'))
        self.assertEqual(sample['checks']['quota']['result'], 'success')

    def test_bad_payload_does_not_claim_remote_checks_failed(self):
        result = subprocess.CompletedProcess([], 0, 'HIVE_OBSERVER_JSON={}\n', '')
        with patch.object(h.subprocess, 'run', return_value=result):
            sample = h.collect(Path('/wrapper'), Path('/probe'))
        self.assertEqual(sample['checks']['ssh']['result'], 'success')
        self.assertEqual(sample['checks']['quota']['result'], 'unknown')

    def test_missing_or_failed_overlap_guard_is_unknown(self):
        source = payload()
        source['storage'] = dict(rc=None, reason='overlap_check_failed', out='')
        sample = h.interpret(source, stamp())
        self.assertEqual(sample['checks']['storage']['result'], 'unknown')

    def test_stranded_previous_request_is_observed_failure(self):
        source = payload()
        source['storage'] = dict(rc=None, reason='prior_request_running', out='')
        self.assertEqual(h.interpret(source, stamp())['checks']['storage']['result'], 'failure')

    def test_archive_permissions_survive_reopen(self):
        h.archive(self.db, h.interpret(payload(), stamp()))
        self.assertEqual((self.directory / 'observations.sqlite3').stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.directory.stat().st_mode & 0o777, 0o700)
        with sqlite3.connect(self.directory / 'observations.sqlite3') as second:
            self.assertEqual(second.execute('SELECT count(*) FROM samples').fetchone()[0], 1)

    def test_incidents_recovery_and_unknown_do_not_invent_duration(self):
        source = payload()
        source['storage']['rc'] = 1
        for offset in (0, 300):
            h.archive(self.db, h.interpret(source, stamp() + offset))
        h.archive(self.db, h.unknown_sample(stamp() + 600, 'transport_failed'))
        row = self.db.execute("SELECT started,last_failure,ended,end_reason FROM incidents WHERE check_name='storage'").fetchone()
        self.assertEqual(row, (stamp(), stamp() + 300, stamp() + 300, 'unknown'))
        h.archive(self.db, h.interpret(source, stamp() + 900))
        h.archive(self.db, h.interpret(payload(), stamp() + 1200))
        rows = self.db.execute("SELECT end_reason FROM incidents WHERE check_name='storage' ORDER BY id").fetchall()
        self.assertEqual(rows, [('unknown',), ('recovered',)])

    def test_gap_closes_episode_and_records_new_one(self):
        source = payload()
        source['quota']['rc'] = 1
        for offset in (0, 1000):
            h.archive(self.db, h.interpret(source, stamp() + offset))
        rows = self.db.execute("SELECT end_reason FROM incidents WHERE check_name='quota' ORDER BY id").fetchall()
        self.assertEqual(rows, [('observation_gap',), (None,)])
        report = h.summarize(self.db, stamp(), stamp() + 1500)
        self.assertEqual(report['gaps'][0]['seconds'], 1000)
        self.assertEqual(report['checks']['quota']['failure'], 2)
        self.assertEqual(report['expected_samples'], 5)

    def test_monthly_rollups_and_report_capacity(self):
        h.archive(self.db, h.interpret(payload(), stamp()))
        source = payload()
        source['quota']['out'] = 'TENANT: abc LOGICAL_DISK_SPACE 1000 bytes 700 bytes (70%)'
        sample = h.interpret(source, stamp() + 300)
        h.archive(self.db, sample)
        text = h.metrics(sample, self.db)
        self.assertIn('monthly_quota_peak_used_bytes{cluster="hive",month="2026-10",path="/quobyte/metabolomicsgrp"} 700', text)
        report = h.summarize(self.db, stamp(), stamp() + 600)
        self.assertEqual(report['capacity']['quota_used_bytes']['growth'], 100)
        self.assertEqual(report['checks']['ssh']['success'], 2)

    def test_rollups_bounded_without_deleting_history(self):
        old = datetime(2020, 1, 1, tzinfo=timezone.utc).timestamp()
        h.archive(self.db, h.interpret(payload(), old))
        sample = h.interpret(payload(), stamp())
        h.archive(self.db, sample)
        self.assertNotIn('2020-01', h.metrics(sample, self.db))
        self.assertEqual(self.db.execute('SELECT count(*) FROM samples').fetchone()[0], 2)

    def test_atomic_output_and_cleanup_on_failure(self):
        target = self.directory / 'sample.prom'
        h.atomic_write(target, 'old\n')
        with patch.object(h.os, 'replace', side_effect=OSError('replacement failed')):
            with self.assertRaises(OSError):
                h.atomic_write(target, 'new\n')
        self.assertEqual(target.read_text(), 'old\n')
        self.assertEqual(list(self.directory.glob('.hive-observer-*')), [])

    def test_publication_is_bounded_atomic_and_no_credentials_in_args(self):
        with patch.object(h.subprocess, 'run') as run:
            h.publish('metric 1\n')
        self.assertEqual(run.call_args.kwargs['timeout'], 30)
        self.assertIn('StrictHostKeyChecking=yes', run.call_args.args[0])
        self.assertIn('os.replace', h.REMOTE_WRITER)
        self.assertIn('lcb_hive_observer.prom', h.REMOTE_WRITER)
        with self.assertRaises(ValueError):
            h.publish('not terminated')

    def test_main_archives_failed_remote_check_and_returns_success(self):
        sample = h.unknown_sample(stamp(), 'transport_failed')
        with patch.object(h, 'collect', return_value=sample), patch.object(h, 'publish') as publish:
            self.assertEqual(h.main(['--state-dir', str(self.directory), '--publish']), 0)
        self.assertIn('check_success{cluster="hive",check="ssh"} 0', publish.call_args.args[0])
        self.assertEqual(self.db.execute('SELECT count(*) FROM samples').fetchone()[0], 1)

    def test_remote_probe_overlap_guard_blocks_launch(self):
        source = Path(h.__file__).with_name('probe.sh').read_text()
        namespace = {}
        exec(source.split("<<'PY'\n", 1)[1].split('result = dict(schema=1)', 1)[0], namespace)
        with patch.object(subprocess, 'run', return_value=subprocess.CompletedProcess([], 0, '', '')), patch.object(subprocess, 'Popen') as launch:
            result = namespace['run'](['/usr/bin/qinfo', '--unit', 'bytes', 'quota', h.PATH], True)
        self.assertEqual(result['reason'], 'prior_request_running')
        launch.assert_not_called()

    def test_remote_probe_uninterruptible_child_wait_is_bounded(self):
        source = Path(h.__file__).with_name('probe.sh').read_text()
        namespace = {}
        exec(source.split("<<'PY'\n", 1)[1].split('result = dict(schema=1)', 1)[0], namespace)
        child = MagicMock()
        child.communicate.side_effect = subprocess.TimeoutExpired([], 8)
        with patch.object(subprocess, 'Popen', return_value=child):
            result = namespace['run'](['/usr/bin/example'])
        self.assertEqual(result['reason'], 'timeout')
        child.kill.assert_called_once()
        self.assertEqual([c.kwargs['timeout'] for c in child.communicate.call_args_list], [8, 0.2])
        child.stdout.close.assert_called_once()

    def write_node_policy(self):
        state = {'schema': 1, 'nodes': {'hive-as-1': {'quarantined': True}, 'hive-as-2': {'quarantined': False}},
                 'desired_hosts': ['hive-as-1', 'hive-as-3'], 'last_manual': ['hive-as-3'], 'publication_generation': 3}
        status = {'schema': 1, 'last_completed_timestamp_seconds': stamp(),
                  'last_success_timestamp_seconds': stamp(), 'last_run_success': True}
        (self.directory / 'state.json').write_text(json.dumps(state))
        (self.directory / 'status.json').write_text(json.dumps(status))
        return state, status

    def test_fresh_node_policy_is_retained_in_year_end_report(self):
        self.write_node_policy()
        sample = h.interpret(payload(), stamp() + 300)
        sample['node_policy'] = h.node_policy_snapshot(self.directory, sample['timestamp'])
        h.archive(self.db, sample)
        summary = h.summarize(self.db, stamp(), stamp() + 600)['node_policy']
        self.assertEqual(summary['peak_desired_exclusions'], 2)
        self.assertEqual(summary['peak_automatic_quarantines'], 1)
        self.assertEqual(summary['affected_nodes'], ['hive-as-1'])

    def test_missing_stale_or_invalid_policy_is_unknown(self):
        self.assertIsNone(h.node_policy_snapshot(self.directory, stamp()))
        state, status = self.write_node_policy()
        self.assertIsNone(h.node_policy_snapshot(self.directory, stamp() + 601))
        state['nodes']['bad-label'] = {'quarantined': True}
        (self.directory / 'state.json').write_text(json.dumps(state))
        self.assertIsNone(h.node_policy_snapshot(self.directory, stamp()))
        self.write_node_policy()
        status['last_completed_timestamp_seconds'] = 10**400
        (self.directory / 'status.json').write_text(json.dumps(status))
        self.assertIsNone(h.node_policy_snapshot(self.directory, stamp()))

    def test_check_durations_include_failed_checks_and_omit_invalid(self):
        source = payload()
        source['ping']['duration_seconds'] = 1.5
        source['nodes']['duration_seconds'] = 2.5
        source['storage'].update(rc=None, reason='timeout', duration_seconds=8.2)
        source['quota']['duration_seconds'] = float('nan')
        sample = h.interpret(source, stamp())
        self.assertEqual(sample['checks']['scheduler']['duration_seconds'], 4)
        self.assertEqual(sample['checks']['storage']['duration_seconds'], 8.2)
        self.assertNotIn('duration_seconds', sample['checks']['quota'])
        h.archive(self.db, sample)
        self.assertIn('check_duration_seconds{cluster="hive",check="storage"} 8.2', h.metrics(sample, self.db))

    def test_report_cli_does_not_probe(self):
        h.archive(self.db, h.interpret(payload(), stamp()))
        with patch.object(h, 'collect') as collect, contextlib.redirect_stdout(io.StringIO()) as output:
            result = h.main(['--state-dir', str(self.directory), '--report', '2026-10..2026-12'])
        self.assertEqual(result, 0)
        collect.assert_not_called()
        self.assertEqual(json.loads(output.getvalue())['samples'], 1)


if __name__ == '__main__':
    unittest.main()
