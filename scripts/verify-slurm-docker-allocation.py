"""Explicit live allocation test; execute via srun, never from offline CI."""
import os
from pathlib import Path
import re
import subprocess
import sys
import uuid

job = sys.argv[1]
if not job.isdecimal():
    raise SystemExit('Expected numeric Slurm job ID')
socket = None
allocation = None
for process in Path('/proc').iterdir():
    if not process.name.isdecimal():
        continue
    try:
        if not (process / 'comm').read_text().startswith('woodpecker'):
            continue
        # Select only the identity and socket, never print or copy credentials.
        entries = (process / 'environ').read_bytes().decode().split('\0')
        identity = next((e for e in entries if e.startswith('WOODPECKER_HOSTNAME=')), '')
        endpoint = next((e for e in entries if e.startswith('DOCKER_HOST=')), '')
        if identity != 'WOODPECKER_HOSTNAME=whiteale-docker-' + job:
            continue
        group = (process / 'cgroup').read_text().strip()
        prefix = '0::/system.slice/slurmstepd.scope/'
        if not group.startswith(prefix):
            raise SystemExit('Docker agent is outside Slurm')
        allocation = group[len('0::'):].split('/step_batch/')[0]
        socket = endpoint.removeprefix('DOCKER_HOST=')
        break
    except (OSError, UnicodeError):
        continue
if not socket or not socket.startswith('unix:///run/woodpecker-docker/'):
    raise SystemExit('No private Docker agent socket in the running allocation')
limits = Path('/sys/fs/cgroup' + allocation)
memory = (limits / 'memory.max').read_text().strip()
cpus = (limits / 'cpuset.cpus.effective').read_text().strip()
if memory == 'max' or int(memory) <= 0 or not cpus:
    raise SystemExit('Missing allocation resource limits')
# srun supplies the enclosing allocation, even though this probe requests
# just one task CPU. Do not use SLURM_CPUS_PER_TASK (the probe's step size).
if os.environ.get('SLURM_JOB_ID') != job:
    raise SystemExit('Probe is not running in the selected Slurm allocation')
match = re.fullmatch(r'(\d+)(?:\(x1\))?', os.environ.get('SLURM_JOB_CPUS_PER_NODE', ''))
if not match:
    raise SystemExit('Expected a single-node Slurm CPU allocation')
requested_cpus = int(match[1])
requested_memory = int(os.environ['SLURM_MEM_PER_NODE']) * 1024**2
cpu_count = 0
for item in cpus.split(','):
    bounds = [int(value) for value in item.split('-')]
    cpu_count += bounds[-1] - bounds[0] + 1
if not 0 < cpu_count <= requested_cpus or int(memory) > requested_memory:
    raise SystemExit('Container allocation limits exceed the Slurm request')
docker = ['docker', '--host=' + socket]
container = subprocess.check_output(docker + [
    'run', '-d', '--name', 'slurm-policy-proof-' + uuid.uuid4().hex[:12],
    'busybox:1.37', 'sleep', '30'], text=True, timeout=90).strip()
try:
    pid = subprocess.check_output(docker + ['inspect', '--format={{.State.Pid}}', container],
                                  text=True, timeout=10).strip()
    group = Path('/proc/' + pid + '/cgroup').read_text().strip()
    if not group.startswith('0::' + allocation + '/'):
        raise SystemExit('Docker container escaped its Slurm allocation')
    print('Verified real Docker container on', os.uname().nodename,
          'Slurm job', job, 'CPUs', cpus, 'memory bytes', memory, 'cgroup', group)
finally:
    subprocess.run(docker + ['rm', '-f', container], check=True, timeout=15,
                   stdout=subprocess.DEVNULL)
