#!/usr/bin/env bash
# Streamed by hpc-ssh.sh to the Hive login node; creates no remote files.
exec /usr/bin/python3 - <<'PY'
import json
import os
import re
import subprocess
import time

ROOT = '/cvmfs/hpc.ucdavis.edu/sw/spack/environments/core/view/generic/slurm/bin/'
PATH = '/quobyte/metabolomicsgrp'
STAT = "import os,json; s=os.statvfs('/quobyte/metabolomicsgrp'); print(json.dumps(dict(size=s.f_blocks*s.f_frsize,used=(s.f_blocks-s.f_bfree)*s.f_frsize,available=s.f_bavail*s.f_frsize)))"


def _run(argv, prevent_overlap=False):
    if prevent_overlap:
        # A killed process can remain in uninterruptible filesystem I/O. Never pile
        # another metadata request onto an existing request owned by this account.
        try:
            prior = subprocess.run(['/usr/bin/pgrep', '-u', str(os.getuid()), '-f',
                                    '^' + re.escape(' '.join(argv)) + '$'],
                                   capture_output=True, timeout=2)
            if prior.returncode == 0:
                return dict(rc=None, reason='prior_request_running', out='')
            if prior.returncode != 1:
                return dict(rc=None, reason='overlap_check_failed', out='')
        except (OSError, subprocess.SubprocessError):
            return dict(rc=None, reason='overlap_check_failed', out='')
    try:
        child = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                 text=True, start_new_session=True)
        try:
            output, _ = child.communicate(timeout=8)
            return dict(rc=child.returncode, reason='completed', out=output[:131072])
        except subprocess.TimeoutExpired:
            child.kill()
            # Do not wait indefinitely for a D-state filesystem child.
            try:
                child.communicate(timeout=0.2)
            except subprocess.TimeoutExpired:
                child.stdout.close()
            return dict(rc=None, reason='timeout', out='')
    except OSError:
        return dict(rc=None, reason='unavailable', out='')


def run(argv, prevent_overlap=False):
    started = time.monotonic()
    observation = _run(argv, prevent_overlap)
    observation['duration_seconds'] = time.monotonic() - started
    return observation


result = dict(schema=1)
result['ping'] = run([ROOT + 'scontrol', 'ping'])
result['nodes'] = run([ROOT + 'sinfo', '-h', '-N', '-p', 'low', '-o', '%N|%T|%C'])
result['storage'] = run(['/usr/bin/python3', '-c', STAT, 'hive-observer-statvfs'], True)
result['quota'] = run(['/usr/bin/qinfo', '--unit', 'bytes', 'quota', PATH], True)
print('HIVE_OBSERVER_JSON=' + json.dumps(result, separators=(',', ':')), flush=True)
PY
