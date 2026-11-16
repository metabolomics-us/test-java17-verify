# Existing Kuma host monitors

The `kuma_compute_push` role runs on Whiteale and restores observations for the
existing eleven push monitors, retaining monitor IDs and all history. Cubert
cannot route directly to the private node-exporter addresses, and the original
push publisher was not found in the current compute images or provisioning.

`collect.py` probes each existing IP directly over HTTP and validates the reported
`node_uname_info` hostname before sending a heartbeat. This checks exporter
reachability and identity, not Slurm allocatability, CPU correctness, application
health, or storage integrity. The three legacy IP-named checks now use the current
inventory names kvm-node-10, kvm-node-11, and eclipse; their IPs are unchanged.

Run `python3 tools/bootstrap-kuma-compute.py` from the administrator workstation
before the first role apply. It uses Cubert's existing local Kuma Socket.IO client,
checks all existing monitor identities before mutation, updates only names,
descriptions and cadence, and transfers only those eleven push tokens to Whiteale
through SSH. No database mutation, administrator credential transfer, notification
configuration, monitor deletion, pause, or history reset occurs. The role fails
closed when `/etc/kuma-compute-push/tokens.json` is absent or not mode 0600; normal
applies retain that private file. Tokens never belong in Git or command arguments.

The timer runs every 60 seconds, with 180-second Kuma heartbeat windows. Four
parallel observations have bounded reads and four-second socket timeouts;
systemd imposes a 55-second whole-run deadline. A failed exporter observation
pushes DOWN with the exact observation boundary. Missing credentials cause no
push. Failed push deliveries fail the unit, while Kuma's existing missing-heartbeat
behavior detects a lost publisher. Redirects are refused, including credential
bearing push redirects. The public push route already existed and remains gated
by each monitor's push-only token.

Validate with:

```sh
python3 -m unittest discover -s ansible/roles/kuma_compute_push/tests
ruff check ansible/roles/kuma_compute_push tools/bootstrap-kuma-compute.py
ssh whiteale sudo systemctl show kuma-compute-push.service -p Result -p ExecMainStatus
```

On 2026-10-22 ten targets returned matching identities. kvm-node-1
(192.168.5.20) was unreachable from Whiteale and remains DOWN. Do not substitute
another host or suppress this check to make the aggregate green.
