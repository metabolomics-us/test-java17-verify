#!/usr/bin/env python3
"""Create private monthly reliability reviews from the local archive; no remote calls."""
import argparse
from datetime import datetime, timezone
import fcntl
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import time

import hive_observer as observer


def next_month(value):
    current = datetime.fromtimestamp(observer.month_start(value), timezone.utc)
    return f'{current.year + (current.month == 12):04d}-{current.month % 12 + 1:02d}'


def make_report(db, period, now):
    start = observer.month_start(period)
    boundary = observer.month_start(next_month(period))
    end = min(boundary, now)
    if end <= start:
        raise ValueError('report period has not started')
    summary = observer.summarize(db, start, end)
    # Incidents in the archive can later acquire recovery times outside this
    # period. Derive period-local runs solely from the frozen sample window.
    summary.pop('incidents')
    episodes = dict.fromkeys(observer.CHECKS, 0)
    active = dict.fromkeys(observer.CHECKS, False)
    previous = None
    for stamp, payload in db.execute(
            'SELECT timestamp,payload FROM samples WHERE timestamp>=? AND timestamp<? ORDER BY timestamp,id',
            (start, end)):
        sample = json.loads(payload)
        if previous is None or stamp - previous > observer.GAP or stamp <= previous:
            active = dict.fromkeys(observer.CHECKS, False)
        for check in observer.CHECKS:
            failed = sample['checks'][check]['result'] == 'failure'
            if failed and not active[check]:
                episodes[check] += 1
            active[check] = failed
        previous = stamp
    recommendations = []
    missing = summary['missing_expected_samples']
    unknown = sum(values['unknown'] for values in summary['checks'].values())
    if missing or unknown:
        recommendations.append(
            f'Review observer coverage: {missing} expected samples are missing and '
            f'{unknown} check results are unknown. Check observer/SSH availability before comparing reliability across months.')
    for check, values in summary['checks'].items():
        if values['failure']:
            recommendations.append(
                f'Review {check} evidence with the service owner: {values["failure"]} failed samples '
                f'in {episodes[check]} observed failure runs. Correlate archived timestamps with service logs; '
                'these observations do not identify a root cause.')
    policy = summary['node_policy']
    if policy and policy['affected_nodes']:
        recommendations.append(
            f'Review the {len(policy["affected_nodes"])} automatically quarantined nodes with HPC support '
            'and compare their probe evidence across months before returning them to workloads.')
    quota = summary['capacity'].get('quota_used_bytes')
    if quota:
        recommendations.append(
            f'Compare tenant quota growth ({quota["growth"]:+d} bytes) and peak usage '
            f'({quota["peak"]} bytes) with the current quota and planned workloads. '
            'This is observed growth over the sampled window; it is not an annual projection.')
    else:
        recommendations.append('Restore valid quota observations before making storage capacity decisions.')
    if not any(values['failure'] for values in summary['checks'].values()):
        recommendations.append('No failed samples were recorded in this window; continue monitoring and retain the coverage limits.')
    return {'schema': 1, 'period_utc': period, 'complete_month': end == boundary,
            'summary': summary, 'failure_episodes': episodes,
            'episode_definition': 'Consecutive failed samples within this report window, separated by success, unknown, or a gap over 450 seconds. A run spanning a month boundary is counted once in each month; do not sum monthly runs as unique incidents.',
            'recommendations': recommendations}


def iso(stamp):
    return datetime.fromtimestamp(stamp, timezone.utc).isoformat() if stamp is not None else 'unknown'


def markdown(report):
    summary = report['summary']
    status = 'completed month' if report['complete_month'] else 'PARTIAL month baseline'
    lines = [f'# Hive reliability — {report["period_utc"]} ({status})', '',
             f'Observation window: {iso(summary["start"])} to {iso(summary["end"])} (end exclusive).', '',
             '## Coverage', '',
             f'- Recorded samples: {summary["samples"]}; expected at five-minute cadence: {summary["expected_samples"]}; missing: {summary["missing_expected_samples"]}.',
             f'- First/last observation: {iso(summary["first_sample"])} / {iso(summary["last_sample"])}.',
             f'- Leading/trailing unsampled seconds: {summary["leading_unsampled_seconds"]:.0f} / {summary["trailing_unsampled_seconds"]:.0f}; internal gaps over 450 seconds: {len(summary["gaps"])}.', '',
             'Unknown checks and unsampled time are not downtime. No exact outage duration or uptime percentage is inferred.', '',
             '## Check evidence', '']
    for check, values in summary['checks'].items():
        lines.append(f'- {check}: {values["success"]} success, {values["failure"]} failure, {values["unknown"]} unknown; {report["failure_episodes"][check]} failure runs.')
        latency = summary['latency_seconds'].get(check)
        if latency:
            lines.append(f'  Attempt latency: p95 {latency["p95_nearest_rank"]:.3f}s, maximum {latency["maximum"]:.3f}s ({latency["samples"]} measured attempts, including unsuccessful checks).')
    lines.extend(['', report['episode_definition'], '', '## Nodes and capacity', ''])
    policy = summary['node_policy']
    if policy:
        lines.extend([f'- Fresh desired-policy snapshots: {policy["fresh_snapshots"]}; unknown snapshots: {policy["unknown_snapshots"]}.',
                      f'- Peak desired exclusions: {policy["peak_desired_exclusions"]}; peak automatic quarantines: {policy["peak_automatic_quarantines"]}.',
                      '- Nodes observed automatically quarantined: ' + (', '.join(policy['affected_nodes']) or 'none') + '.'])
    else:
        lines.append('- Node-policy evidence: unknown (no fresh valid snapshots).')
    lines.append('- Desired exclusions are not proof of successful policy publication or per-node downtime.')
    for metric, values in summary['capacity'].items():
        lines.append(f'- {metric}: first {values["first"]} bytes; last {values["last"]} bytes; peak {values["peak"]} bytes; net growth {values["growth"]:+d} bytes.')
        lines.append(f'  Capacity observation window: {iso(values["first_timestamp"])} to {iso(values["last_timestamp"])}.')
    lines.extend(['', '## Recommended follow-up', ''])
    lines.extend('- ' + recommendation for recommendation in report['recommendations'])
    return '\n'.join(lines) + '\n'


def write_if_changed(path, content):
    if path.exists() and path.read_text() == content:
        os.chmod(path, 0o600)
        return
    descriptor, temporary = tempfile.mkstemp(prefix='.' + path.name, dir=path.parent)
    try:
        with os.fdopen(descriptor, 'w') as output:
            output.write(content)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def generate(directory, now, include_partial=False):
    source = directory / 'observations.sqlite3'
    if not source.is_file():
        raise FileNotFoundError('observer archive is absent')
    reports = directory / 'reports'
    reports.mkdir(mode=0o700, exist_ok=True)
    os.chmod(reports, 0o700)
    with (reports / '.lock').open('a') as lock:
        os.chmod(reports / '.lock', 0o600)
        fcntl.flock(lock, fcntl.LOCK_EX)
        db = sqlite3.connect(source.resolve().as_uri() + '?mode=ro', uri=True, timeout=10)
        try:
            db.execute('BEGIN')  # One consistent snapshot while the observer writes.
            first = db.execute('SELECT MIN(timestamp) FROM samples WHERE timestamp<?', (now,)).fetchone()[0]
            if first is None:
                return []
            period = observer.month(first)
            current = observer.month(now)
            written = []
            while period < current or (include_partial and period == current):
                report = make_report(db, period, now)
                suffix = '' if report['complete_month'] else '-partial'
                stem = reports / (period + suffix)
                write_if_changed(stem.with_suffix('.json'), json.dumps(report, indent=2, sort_keys=True) + '\n')
                write_if_changed(stem.with_suffix('.md'), markdown(report))
                written.append(period + suffix)
                period = next_month(period)
            return written
        finally:
            db.close()


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--state-dir', type=Path, default=Path.home() / '.local/state/hive-observer')
    parser.add_argument('--include-partial', action='store_true', help='Also write an explicitly labelled current-month baseline.')
    args = parser.parse_args(argv)
    os.umask(0o077)
    periods = generate(args.state_dir, time.time(), args.include_partial)
    print('Hive monthly reviews: ' + (', '.join(periods) if periods else 'no completed month with recorded history yet'))
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
