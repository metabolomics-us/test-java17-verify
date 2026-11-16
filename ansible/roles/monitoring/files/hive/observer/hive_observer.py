#!/usr/bin/env python3
"""Observe Hive metadata externally and archive sampled evidence on Bender."""
import argparse
from collections import Counter
from datetime import datetime, timezone
import fcntl
import json
import os
from pathlib import Path
import re
import shlex
import sqlite3
import subprocess
import sys
import tempfile
import time

CHECKS = ('ssh', 'scheduler', 'storage', 'quota')
PATH = '/quobyte/metabolomicsgrp'
PREFIX = 'lcb_hive_observer_'
INTERVAL = 300
GAP = 450  # Observations more than 1.5 polling intervals apart are discontinuous.
MAX_BYTES = 1048576
REMOTE_WRITER = '''import os,sys,tempfile
from pathlib import Path
p=Path('/var/lib/node_exporter/textfile_collector/lcb_hive_observer.prom')
b=sys.stdin.buffer.read(1048577)
if len(b)>1048576 or not b.endswith(b'\\n'): raise ValueError('invalid payload')
fd,tmp=tempfile.mkstemp(prefix='.lcb-hive-observer-',dir=p.parent)
try:
 with os.fdopen(fd,'wb') as f:
  f.write(b); f.flush(); os.fsync(f.fileno()); os.fchmod(f.fileno(),0o644)
 os.replace(tmp,p)
finally:
 if os.path.exists(tmp): os.unlink(tmp)
'''


def integer(value):
    return type(value) is int and 0 <= value <= 2**63 - 1


def parse_quota(text):
    rows = re.findall(r'^\s*TENANT:\s+\S+\s+LOGICAL_DISK_SPACE\s+(\d+) bytes\s+(\d+) bytes(?:\s+\([^\n]*\))?\s*$', text, re.M)
    if len(rows) != 1:
        raise ValueError('missing or ambiguous tenant quota')
    limit, used = map(int, rows[0])
    if not integer(limit) or not integer(used) or limit == 0:
        raise ValueError('invalid quota')
    return {'quota_limit_bytes': limit, 'quota_used_bytes': used}


def parse_storage(text):
    values = json.loads(text)
    if not isinstance(values, dict) or set(values) != {'size', 'used', 'available'}:
        raise ValueError('invalid filesystem counters')
    if not all(integer(v) for v in values.values()) or values['size'] == 0:
        raise ValueError('invalid filesystem capacity')
    if values['used'] > values['size'] or values['available'] > values['size'] - values['used']:
        raise ValueError('inconsistent filesystem counters')
    return {'storage_' + k + '_bytes': v for k, v in values.items()}


def parse_nodes(text):
    nodes = {}
    for line in text.splitlines():
        name, state, cpus = line.split('|')
        if not re.fullmatch(r'hive-[a-zA-Z0-9-]{1,100}', name):
            raise ValueError('invalid node name')
        if not re.fullmatch(r'[a-zA-Z_]{1,32}[*~#+!%$@^\-]*', state):
            raise ValueError('invalid scheduler state')
        # Preserve Slurm flags verbatim. No inference that e.g. mixed- is unhealthy.
        if not re.fullmatch(r'\d+/\d+/\d+/\d+', cpus) or name in nodes:
            raise ValueError('invalid or duplicated node')
        nodes[name] = state
    if not nodes:
        raise ValueError('empty scheduler inventory')
    return dict(Counter(nodes.values()))


def unknown_sample(stamp, reason):
    return {'timestamp': stamp, 'checks': {
        c: {'result': 'failure' if c == 'ssh' else 'unknown', 'reason': reason}
        for c in CHECKS}, 'values': {}, 'nodes': {}}


def interpret(payload, stamp):
    sample = unknown_sample(stamp, 'invalid_payload')
    sample['checks']['ssh'] = {'result': 'success', 'reason': 'connected'}
    if not isinstance(payload, dict) or payload.get('schema') != 1:
        return sample
    for check, parts, parser in (
        ('storage', ('storage',), parse_storage),
        ('quota', ('quota',), parse_quota),
        ('scheduler', ('ping', 'nodes'), parse_nodes),
    ):
        observations = [payload.get(p) for p in parts]
        if any(not isinstance(v, dict) or not isinstance(v.get('out'), str) for v in observations):
            continue
        bad = next((v for v in observations if v.get('rc') != 0), None)
        if bad is not None:
            reason = bad.get('reason')
            reason = reason if reason in ('timeout', 'prior_request_running', 'overlap_check_failed', 'unavailable') else 'command_failed'
            # A prior stranded request is evidence of a continuing blocked check;
            # inability to check for one is unknown, not a storage failure.
            result = 'unknown' if reason in ('overlap_check_failed', 'unavailable') else 'failure'
            sample['checks'][check] = {'result': result, 'reason': reason}
            continue
        try:
            if check == 'scheduler':
                if not re.search(r'^Slurmctld\(primary\) at \S+ is UP\s*$', observations[0]['out'], re.M):
                    sample['checks'][check] = {'result': 'failure', 'reason': 'controller_not_up'}
                    continue
                sample['nodes'] = parser(observations[1]['out'])
            else:
                sample['values'].update(parser(observations[0]['out']))
            sample['checks'][check] = {'result': 'success', 'reason': 'measured'}
        except (ValueError, TypeError, OverflowError):
            sample['checks'][check] = {'result': 'unknown', 'reason': 'invalid_measurement'}
    for check, parts in (('scheduler', ('ping', 'nodes')), ('storage', ('storage',)), ('quota', ('quota',))):
        durations = [payload.get(p, {}).get('duration_seconds') if isinstance(payload.get(p), dict) else None for p in parts]
        if all(type(value) in (int, float) and 0 <= value <= 45 for value in durations):
            elapsed = sum(durations)
            if elapsed <= 45:
                sample['checks'][check]['duration_seconds'] = elapsed
    return sample


def _collect(wrapper, probe):
    command = ['bash', str(wrapper), '-t', '43', '--connect', '10',
               '-o', 'StrictHostKeyChecking=yes', '-o', 'ForwardAgent=no',
               '--exec', str(probe), 'hive', '--']
    try:
        result = subprocess.run(command, capture_output=True, text=True, timeout=45, check=False)
    except subprocess.TimeoutExpired:
        return unknown_sample(time.time(), 'transport_timeout')
    except OSError:
        return unknown_sample(time.time(), 'transport_unavailable')
    stamp = time.time()
    if result.returncode != 0:
        return unknown_sample(stamp, 'transport_failed')
    lines = [line.removeprefix('HIVE_OBSERVER_JSON=') for line in result.stdout.splitlines()
             if line.startswith('HIVE_OBSERVER_JSON=')]
    try:
        if len(lines) != 1 or len(lines[0]) > MAX_BYTES:
            raise ValueError('missing response')
        return interpret(json.loads(lines[0]), stamp)
    except (ValueError, TypeError, OverflowError):
        sample = unknown_sample(stamp, 'invalid_payload')
        sample['checks']['ssh'] = {'result': 'success', 'reason': 'connected'}
        return sample


def collect(wrapper, probe):
    started = time.monotonic()
    sample = _collect(wrapper, probe)
    elapsed = time.monotonic() - started
    if 0 <= elapsed <= 45:
        sample['checks']['ssh']['duration_seconds'] = elapsed
    return sample


def node_policy_snapshot(directory, now):
    """Archive only bounded, fresh local controller evidence; never manufacture zeroes."""
    try:
        values = []
        for filename in ('state.json', 'status.json'):
            with (directory / filename).open('rb') as handle:
                raw = handle.read(MAX_BYTES + 1)
            if len(raw) > MAX_BYTES:
                return None
            values.append(json.loads(raw))
        state, status = values
        if not isinstance(state, dict) or state.get('schema') != 1 or not isinstance(status, dict) or status.get('schema') != 1:
            return None
        completed = status.get('last_completed_timestamp_seconds')
        success_at = status.get('last_success_timestamp_seconds')
        for value in (completed, success_at):
            if type(value) not in (int, float) or not 0 <= value <= 1e12:
                return None
        if not 0 <= now - completed <= 600 or success_at > completed or type(status.get('last_run_success')) is not bool:
            return None
        generation = state.get('publication_generation')
        nodes = state.get('nodes')
        if not integer(generation) or not isinstance(nodes, dict) or len(nodes) > 2000:
            return None
        def host(value):
            return isinstance(value, str) and re.fullmatch(r'hive-[a-zA-Z0-9-]{1,100}', value)
        quarantined = []
        for name, node in nodes.items():
            if not host(name) or not isinstance(node, dict) or type(node.get('quarantined')) is not bool:
                return None
            if node['quarantined']:
                quarantined.append(name)
        for key in ('desired_hosts', 'last_manual'):
            value = state.get(key)
            if not isinstance(value, list) or len(value) > 2000 or not all(host(n) for n in value) or len(set(value)) != len(value):
                return None
        return {'observed_at': completed, 'desired_hosts': sorted(state['desired_hosts']),
                'quarantined_hosts': sorted(quarantined), 'manual_hosts': sorted(state['last_manual']),
                'generation': generation, 'last_run_success': status['last_run_success']}
    except (OSError, ValueError, TypeError, OverflowError):
        return None


def open_archive(directory):
    directory.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(directory, 0o700)
    target = directory / 'observations.sqlite3'
    # Create privately before SQLite opens; journal files inherit database mode.
    fd = os.open(target, os.O_WRONLY | os.O_CREAT, 0o600)
    os.close(fd)
    os.chmod(target, 0o600)
    db = sqlite3.connect(target, timeout=10)
    db.executescript('''
        CREATE TABLE IF NOT EXISTS samples (
            id INTEGER PRIMARY KEY, timestamp REAL NOT NULL, payload TEXT NOT NULL);
        CREATE INDEX IF NOT EXISTS sample_time ON samples(timestamp);
        CREATE TABLE IF NOT EXISTS incidents (
            id INTEGER PRIMARY KEY, check_name TEXT NOT NULL,
            started REAL NOT NULL, last_failure REAL NOT NULL,
            ended REAL, end_reason TEXT);
        CREATE INDEX IF NOT EXISTS incident_time ON incidents(started);
    ''')
    return db


def archive(db, sample):
    stamp = sample['timestamp']
    with db:
        previous = db.execute('SELECT timestamp FROM samples ORDER BY id DESC LIMIT 1').fetchone()
        discontinuity = previous is not None and (stamp - previous[0] > GAP or stamp <= previous[0])
        if discontinuity:
            db.execute("UPDATE incidents SET ended=last_failure,end_reason='observation_gap' WHERE ended IS NULL")
        for name, value in sample['checks'].items():
            active = db.execute('SELECT id FROM incidents WHERE check_name=? AND ended IS NULL', (name,)).fetchone()
            if value['result'] == 'failure':
                if active:
                    db.execute('UPDATE incidents SET last_failure=? WHERE id=?', (stamp, active[0]))
                else:
                    db.execute('INSERT INTO incidents(check_name,started,last_failure) VALUES(?,?,?)', (name, stamp, stamp))
            elif active:
                # Unknown terminates continuity at last observed failure, not now.
                db.execute('UPDATE incidents SET ended=?,end_reason=? WHERE id=?',
                           (stamp if value['result'] == 'success' else None,
                            'recovered' if value['result'] == 'success' else 'unknown', active[0]))
                if value['result'] == 'unknown':
                    db.execute('UPDATE incidents SET ended=last_failure WHERE id=?', (active[0],))
        db.execute('INSERT INTO samples(timestamp,payload) VALUES(?,?)',
                   (stamp, json.dumps(sample, separators=(',', ':'))))


def month(stamp):
    return datetime.fromtimestamp(stamp, timezone.utc).strftime('%Y-%m')


def month_start(value):
    if not re.fullmatch(r'\d{4}-\d{2}', value):
        raise ValueError('month must be YYYY-MM')
    return datetime.strptime(value, '%Y-%m').replace(tzinfo=timezone.utc).timestamp()


def summarize(db, start, end):
    rows = [(stamp, json.loads(payload)) for stamp, payload in db.execute(
        'SELECT timestamp,payload FROM samples WHERE timestamp>=? AND timestamp<? ORDER BY timestamp,id', (start, end))]
    counts = {c: {r: 0 for r in ('success', 'failure', 'unknown')} for c in CHECKS}
    for _, sample in rows:
        for c in CHECKS:
            counts[c][sample['checks'][c]['result']] += 1
    times = [stamp for stamp, _ in rows]
    gaps = [(a, b) for a, b in zip(times, times[1:]) if b - a > GAP]
    capacity = {}
    for metric in ('quota_used_bytes', 'storage_used_bytes'):
        points = [(stamp, s['values'][metric]) for stamp, s in rows if metric in s['values']]
        if points:
            capacity[metric] = {'first': points[0][1], 'last': points[-1][1],
                                'peak': max(v for _, v in points),
                                'growth': points[-1][1] - points[0][1],
                                'first_timestamp': points[0][0], 'last_timestamp': points[-1][0]}
    incidents = [dict(zip(('check', 'started', 'last_failure', 'ended', 'end_reason'), r)) for r in db.execute(
        'SELECT check_name,started,last_failure,ended,end_reason FROM incidents WHERE started<? AND COALESCE(ended,?)>=? ORDER BY started',
        (end, end, start))]
    policies = [(stamp, sample['node_policy']) for stamp, sample in rows if sample.get('node_policy') is not None]
    policy_summary = None
    if policies:
        policy_summary = {'fresh_snapshots': len(policies),
                          'unknown_snapshots': len(rows) - len(policies),
                          'peak_desired_exclusions': max(len(v['desired_hosts']) for _, v in policies),
                          'peak_automatic_quarantines': max(len(v['quarantined_hosts']) for _, v in policies),
                          'affected_nodes': sorted({node for _, v in policies for node in v['quarantined_hosts']}),
                          'first_snapshot': policies[0][0], 'last_snapshot': policies[-1][0]}
    latency = {}
    for check in CHECKS:
        durations = sorted(sample['checks'][check]['duration_seconds'] for _, sample in rows
                           if 'duration_seconds' in sample['checks'][check])
        if durations:
            latency[check] = {'samples': len(durations),
                              'mean': sum(durations) / len(durations),
                              'maximum': durations[-1],
                              'p95_nearest_rank': durations[(len(durations) * 95 + 99) // 100 - 1]}
    expected = max(0, int((end - start) / INTERVAL))
    return {'start': start, 'end': end, 'samples': len(rows), 'checks': counts,
            'first_sample': times[0] if times else None, 'last_sample': times[-1] if times else None,
            'expected_samples': expected,
            'missing_expected_samples': max(0, expected - len(rows)),
            'leading_unsampled_seconds': max(0, times[0] - start) if times else max(0, end - start),
            'trailing_unsampled_seconds': max(0, end - times[-1]) if times else 0,
            'gaps': [{'after': a, 'before': b, 'seconds': b - a} for a, b in gaps],
            'capacity': capacity, 'incidents': incidents, 'node_policy': policy_summary,
            'latency_seconds': latency,
            'note': 'Samples are observations every 300 seconds. Unknown checks and unsampled time are not downtime. Incident times bracket observations, not exact outage boundaries.'}


def monthly(db, now):
    current = datetime.fromtimestamp(now, timezone.utc)
    ordinal = current.year * 12 + current.month - 1
    earliest = ordinal - 23
    first = datetime(earliest // 12, earliest % 12 + 1, 1, tzinfo=timezone.utc).timestamp()
    buckets = {}
    for stamp, payload in db.execute('SELECT timestamp,payload FROM samples WHERE timestamp>=? AND timestamp<=? ORDER BY timestamp,id', (first, now)):
        key = month(stamp)
        b = buckets.setdefault(key, {'counts': {c: Counter() for c in CHECKS}, 'incidents': Counter(), 'quota': []})
        sample = json.loads(payload)
        for c in CHECKS:
            b['counts'][c][sample['checks'][c]['result']] += 1
        if 'quota_used_bytes' in sample['values']:
            b['quota'].append(sample['values']['quota_used_bytes'])
    for stamp, check in db.execute('SELECT started,check_name FROM incidents WHERE started>=? AND started<=?', (first, now)):
        key = month(stamp)
        if key in buckets:
            buckets[key]['incidents'][check] += 1
    return buckets


def metrics(sample, db):
    lines = []
    described = set()

    def emit(name, value, help_text, labels=None):
        name = PREFIX + name
        if name not in described:
            lines.extend(['# HELP ' + name + ' ' + help_text, '# TYPE ' + name + ' gauge'])
            described.add(name)
        tags = {'cluster': 'hive', **(labels or {})}
        label = ','.join(k + '=' + json.dumps(v) for k, v in tags.items())
        lines.append(name + '{' + label + '} ' + str(value))

    emit('collection_timestamp_seconds', sample['timestamp'], 'Time of the latest completed external observation, even if checks failed.')
    for c, check in sample['checks'].items():
        emit('check_success', int(check['result'] == 'success'), 'One for a successful current check; zero for failure or unknown.', {'check': c})
        emit('check_observed', int(check['result'] != 'unknown'), 'One for an observed success or failure; zero means unavailable evidence.', {'check': c})
        emit('check_timestamp_seconds', sample['timestamp'], 'Time of the current check attempt; consult check_observed and check_success.', {'check': c})
        if 'duration_seconds' in check:
            emit('check_duration_seconds', check['duration_seconds'], 'Elapsed check time including unsuccessful attempts; SSH includes the entire remote probe.', {'check': c})
    for name, value in sample['values'].items():
        emit(name, value, 'Current filesystem statvfs bytes (not tenant quota).' if name.startswith('storage_') else 'Current tenant logical quota bytes reported by qinfo.', {'path': PATH})
    for state, count in sorted(sample['nodes'].items()):
        emit('scheduler_nodes', count, 'Nodes reported by sinfo for low partition; state flags preserved.', {'state': state})
    for key, bucket in sorted(monthly(db, sample['timestamp']).items()):
        for c in CHECKS:
            for outcome in ('success', 'failure', 'unknown'):
                emit('monthly_check_samples', bucket['counts'][c][outcome], 'Archived monthly check observations; missing polling intervals are not counted.', {'month': key, 'check': c, 'result': outcome})
            emit('monthly_check_incidents', bucket['incidents'][c], 'Observed failure episode starts in the month; continuity ends on unknown or polling gap.', {'month': key, 'check': c})
        if bucket['quota']:
            for kind, value in [('first', bucket['quota'][0]), ('last', bucket['quota'][-1]), ('peak', max(bucket['quota']))]:
                emit('monthly_quota_' + kind + '_used_bytes', value, 'Archived monthly tenant quota observation; not an extrapolation.', {'month': key, 'path': PATH})
    return '\n'.join(lines) + '\n'


def atomic_write(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix='.hive-observer-', dir=path.parent)
    try:
        with os.fdopen(fd, 'w') as handle:
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
            os.fchmod(handle.fileno(), 0o600)
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def publish(text):
    if len(text.encode()) > MAX_BYTES or not text.endswith('\n'):
        raise ValueError('invalid metrics payload')
    subprocess.run(['ssh', '-T', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes',
                    '-o', 'ConnectTimeout=10', '-o', 'ForwardAgent=no', '-o', 'ClearAllForwardings=yes',
                    'whiteale.fiehnlab.ucdavis.edu', shlex.join(['/usr/bin/python3', '-c', REMOTE_WRITER])],
                   input=text, text=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                   timeout=30, check=True)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--state-dir', type=Path, default=Path.home() / '.local/state/hive-observer')
    parser.add_argument('--ssh-wrapper', type=Path, default=Path.home() / '.agents/skills/ucd-hpc/scripts/hpc-ssh.sh')
    parser.add_argument('--probe', type=Path, default=Path(__file__).with_name('probe.sh'))
    parser.add_argument('--node-health-dir', type=Path, default=Path.home() / '.local/state/lcb-node-health')
    parser.add_argument('--output', type=Path)
    parser.add_argument('--publish', action='store_true')
    parser.add_argument('--report', metavar='YYYY-MM[..YYYY-MM]', help='Inclusive UTC month range; JSON report from the local archive only.')
    args = parser.parse_args(argv)
    os.umask(0o077)
    db = open_archive(args.state_dir)
    if args.report:
        parts = args.report.split('..')
        start = month_start(parts[0])
        last = datetime.fromtimestamp(month_start(parts[-1]), timezone.utc)
        end = datetime(last.year + (last.month == 12), last.month % 12 + 1, 1, tzinfo=timezone.utc).timestamp()
        if len(parts) > 2 or end <= start:
            parser.error('invalid month range')
        print(json.dumps(summarize(db, start, min(end, time.time())), indent=2))
        return 0
    with (args.state_dir / 'observer.lock').open('a') as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return 0
        sample = collect(args.ssh_wrapper, args.probe)
        sample['node_policy'] = node_policy_snapshot(args.node_health_dir, sample['timestamp'])
        archive(db, sample)
        text = metrics(sample, db)
        if args.output:
            atomic_write(args.output, text)
        if args.publish:
            publish(text)
        elif not args.output:
            print(text, end='')
        return 0  # A failed remote check is useful, successfully recorded evidence.


if __name__ == '__main__':
    try:
        raise SystemExit(main())
    except (OSError, ValueError, sqlite3.Error, subprocess.SubprocessError) as error:
        print('Hive observer failed locally: ' + type(error).__name__ + '; check metrics freshness', file=sys.stderr)
        raise SystemExit(1)
