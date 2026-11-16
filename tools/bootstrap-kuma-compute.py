#!/usr/bin/env python3
"""Reconcile existing monitor metadata and privately install their push-only tokens.

Uses Cubert's existing local authenticated management context, never its database.
Runs from the administrator workstation; existing SSH host verification applies.
No monitor is created, deleted, paused, or reassigned to another IP.
"""
import json
import shlex
import subprocess

REMOTE_EXPORT = r'''
import importlib.util,json
s=importlib.util.spec_from_file_location('p','/scripts/kuma_llm_monitor.py')
m=importlib.util.module_from_spec(s);s.loader.exec_module(m)
api=m.kuma_connect()
api.get_monitors()  # Wait for the existing auto-login monitor-list event.
rows=[(10,'kvm-node-1','kvm-node-1'),(11,'kvm-node-3','kvm-node-3'),
(12,'kvm-node-4','kvm-node-4'),(13,'kvm-node-5','kvm-node-5'),
(14,'kvm-node-6','kvm-node-6'),(15,'kvm-node-7','kvm-node-7'),
(16,'kvm-node-8','kvm-node-8'),(17,'kvm-node-9','kvm-node-9'),
(18,'kvm-node-5.29','kvm-node-10'),(19,'kvm-node-5.30','kvm-node-11'),
(20,'kvm-node-5.160','eclipse')]
monitors=[]
for mid,old,host in rows:
 v=api.get_monitor(mid)
 if v.get('type')!='push' or v.get('name') not in (old+' (compute)',host+' (node exporter)'):
  raise ValueError('Unexpected existing monitor identity')
 if not v.get('active'):
  raise ValueError('Existing monitor was paused; do not silently reactivate')
 monitors.append((v,host))
result={}
for v,host in monitors:
 desired=dict(name=host+' (node exporter)',interval=180,retryInterval=180,
 description='Direct node exporter HTTP and hostname check from Whiteale every 60s. Preserves original monitor history. Does not prove Slurm allocatability, storage integrity, or application health. Missing pushes indicate lost monitoring.')
 if any(v.get(k)!=value for k,value in desired.items()):api.edit_monitor(v['id'],**desired)
 result[str(v['id'])]=v['pushToken']
api.disconnect()
print(json.dumps(result))
'''
REMOTE_INSTALL = r'''
import json,os,pathlib,re,sys,tempfile
value=json.load(sys.stdin)
if set(value)!={str(i) for i in range(10,21)} or any(not isinstance(v,str) or not re.fullmatch(r'[A-Za-z0-9_-]{5,128}',v) for v in value.values()):raise ValueError('Invalid token set')
d=pathlib.Path('/etc/kuma-compute-push');d.mkdir(mode=0o700,exist_ok=True);os.chmod(d,0o700)
p=d/'tokens.json';encoded=(json.dumps(value,sort_keys=True)+'\n').encode()
if p.exists() and p.read_bytes()==encoded:os.chmod(p,0o600)
else:
 fd,tmp=tempfile.mkstemp(dir=d,prefix='.tokens-')
 with os.fdopen(fd,'wb') as f:f.write(encoded);f.flush();os.fsync(f.fileno())
 os.chmod(tmp,0o600);os.replace(tmp,p)
print('Eleven push-only monitor tokens installed privately')
'''


def main():
    try:
        exported = subprocess.run(['ssh','-o','BatchMode=yes','192.168.137.250',
            'sudo -n docker exec -i llm-push python -'], input=REMOTE_EXPORT.encode(),
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=120, check=True)
        json.loads(exported.stdout)  # Refuse any unrelated stdout or diagnostics.
        result = subprocess.run(['ssh','-o','BatchMode=yes','whiteale',
            'sudo -n python3 -c '+shlex.quote(REMOTE_INSTALL)], input=exported.stdout,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30, check=True)
    except (subprocess.SubprocessError, ValueError):
        raise SystemExit('Kuma reconciliation/token transfer failed; credential output suppressed') from None
    print(result.stdout.decode().strip())


if __name__ == '__main__':
    main()
