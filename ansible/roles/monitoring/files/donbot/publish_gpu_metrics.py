#!/usr/bin/env python3
"""Publish observed Donbot GPU samples over SSH; never alias them to Fry."""
import math
import re
import subprocess
import time

HOST = '192.168.137.10'
SSH = ['ssh', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes', '-o', 'ConnectTimeout=5']
SAMPLE = re.compile(r'([a-zA-Z_:][a-zA-Z0-9_:]*)(\{.*\})?\s+(\S+)$')
PUBLISH = """import os,sys,tempfile
from pathlib import Path
root=Path('/var/lib/node_exporter/textfile_collector')
data=sys.stdin.buffer.read(1048577)
if len(data)>1048576: raise ValueError('metrics too large')
fd,name=tempfile.mkstemp(prefix='.donbot-gpu-',dir=root)
try:
 with os.fdopen(fd,'wb') as f:
  f.write(data);f.flush();os.fchmod(f.fileno(),0o644);os.fsync(f.fileno())
 os.replace(name,root/'donbot_gpu.prom')
finally:
 if os.path.exists(name):os.unlink(name)
"""


def render(raw, now):
    """Reject identity/schema errors rather than republishing old GPU values."""
    if not math.isfinite(now) or now <= 0:
        raise ValueError('invalid collection timestamp')
    lines = raw.splitlines()
    if not lines or lines[0] != 'donbot':
        raise ValueError('source identity mismatch')
    samples = []
    info = False
    for line in lines[1:]:
        if line.startswith(('# HELP nvidia_', '# TYPE nvidia_')):
            samples.append(line)
            continue
        if not line or line.startswith('#'):
            continue
        match = SAMPLE.fullmatch(line)
        if not match:
            raise ValueError('malformed exporter sample')
        name, labels, value = match.groups()
        if not name.startswith('nvidia_'):
            continue
        float(value)  # Prometheus numbers include NaN and +/-Inf.
        if labels and re.search(r'(?:\{|,)\s*gpu_host\s*=', labels):
            raise ValueError('conflicting host label')
        labels = (labels[:-1] + ',' if labels and labels != '{}' else '{')
        samples.append(f'{name}{labels}gpu_host="donbot"}} {value}')
        if name == 'nvidia_smi_gpu_info':
            info = True
    if not info:
        raise ValueError('GPU identity samples unavailable')
    return '\n'.join(samples) + '\n' + status(1, now)


def status(success, now):
    return ('# HELP donbot_gpu_collection_success Whether the latest Donbot GPU collection succeeded.\n'
            '# TYPE donbot_gpu_collection_success gauge\n'
            f'donbot_gpu_collection_success{{gpu_host="donbot"}} {success}\n'
            '# HELP donbot_gpu_collection_timestamp_seconds Unix time of the latest collection attempt.\n'
            '# TYPE donbot_gpu_collection_timestamp_seconds gauge\n'
            f'donbot_gpu_collection_timestamp_seconds{{gpu_host="donbot"}} {now:.3f}\n')


def main():
    now = time.time()
    try:
        observed = subprocess.run(
            SSH + [HOST, 'hostname; curl --fail --silent --show-error --max-time 15 http://127.0.0.1:9835/metrics'],
            check=True, capture_output=True, text=True, timeout=25)
        payload = render(observed.stdout, now)
    except (subprocess.SubprocessError, OSError, ValueError):
        payload = status(0, now)
    # Failure publishes explicit visibility loss without retaining stale GPU samples.
    import shlex
    try:
        subprocess.run(SSH + ['whiteale', 'python3 -c ' + shlex.quote(PUBLISH)],
                       input=payload, text=True, capture_output=True, check=True, timeout=25)
    except (subprocess.SubprocessError, OSError):
        raise SystemExit('Donbot metrics publication failed; check collection freshness') from None


if __name__ == '__main__':
    main()
