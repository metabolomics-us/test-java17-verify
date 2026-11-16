# Donbot GPU telemetry

Observed `192.168.137.10` identifies itself as **donbot**, with two RTX 2080 Ti
GPUs. This does not prove it is the former Fry host. Preserve Fry's separate
unresolved monitor and history until inventory confirms its fate.

`ansible/playbooks/donbot-gpu.yml` restores the existing intended exporter unit,
with an unprivileged account and loopback-only port 9835. Its binary is the
upstream `utkuozdemir/nvidia_gpu_exporter` release v1.2.0, Linux x86_64 tarball,
SHA256 `2ef22985d0370af8c35e57854b0200d15603d82288f40ed9d79526f5bb0fce61`.
Download that asset and verify against its official `checksums.txt` before
supplying `donbot_gpu_exporter_binary_file`. The explicit query field list avoids
v1.2.0 AUTO discovery crashing on driver 580's newly added `[us]` field names.
No GPU reset, model loading, driver change, or workload cancellation is involved.

```sh
cd ansible
ansible-playbook -i inventory/donbot-monitoring.ini playbooks/donbot-gpu.yml -e donbot_gpu_exporter_binary_file=/private/path/nvidia_gpu_exporter
```

Run `bash install.sh` on Bender to install the one-minute user timer. It verifies
SSH host identity, fetches loopback NVIDIA observations, preserves UUID labels,
and attaches `gpu_host="donbot"`. Known-host authenticated SSH atomically
publishes `/var/lib/node_exporter/textfile_collector/donbot_gpu.prom` on Whiteale.
No public port or Prometheus configuration change is required.

Dashboard consumers must require `donbot_gpu_collection_success == 1` and
`time() - donbot_gpu_collection_timestamp_seconds < 180`. Failed source reads
replace GPU samples with explicit collection failure; failed publication leaves
last observations visibly aging. Never count old samples as current healthy GPUs.

On 2026-10-22 at 19:20:02, Donbot's kernel logged NVIDIA Xid 31 (MMU fault) on
GPU `GPU-b995fb7d-791b-bb1e-1dcd-0eb0c3bb29dd` during `llama-bench`. Both GPUs
answered read-only `nvidia-smi` later. This is an observed fault, not proof of
permanent hardware damage or recovery; keep it in incident evidence.

Validation: `python3 -m unittest discover -s .`, Ruff, Ansible repeat unchanged,
loopback binding, `promtool check metrics`, and central Prometheus samples.
