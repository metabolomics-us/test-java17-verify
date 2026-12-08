# Docker CI runs only through Slurm

Whiteale's controller (kvm-node-12) does not run slurmd and is not a
Slurm compute node. It hosts the CI server, not CI build containers.
`woodpecker_local_agent: false` retires the old head Docker agent, disables
its service, installs a systemd start guard, and removes its obsolete watchdog.
The Docker daemon remains available to hosted application services.

`wpci-project-dispatch.timer` submits project-scoped workers using `sbatch`.
The default is 4 logical CPUs and 8 GiB, with overrides in
`project-ci-resources.md`. The legacy `wpci-docker-pool.timer` stays disabled
once project-scoped scheduling is enabled. Its
rootless Docker daemon and all build containers inherit the allocation's
CPU and memory cgroups; the launcher verifies containment before registering.
Workflows with `backend: docker` queue when no matching worker is available.
Do not start a replacement agent against the controller's Docker socket.

The operator policy reserves at least 50% of any head node's CPU cores and
RAM for host services. Whiteale meets this by allocating zero head-node
resources to CI jobs. This is not a new restriction on compute nodes.
Before enabling any future head-node Slurm execution, implement aggregate
CPU and memory limits of at most 50%; per-job limits alone are insufficient.

Verify `systemctl is-active woodpecker-agent` is inactive,
`systemctl is-enabled woodpecker-agent` is disabled, and the start guard is
present. Confirm no `wp_` build containers run on the head. Use `squeue` to
locate `wpci-whiteale-docker` allocations, then inspect the agent, daemon and
container `/proc/<pid>/cgroup` paths inside the allocation; check its
`cpuset.cpus.effective` and `memory.max`. Do not print agent environment secrets.

To apply retirement without rendering credential-bearing templates, include
`roles/woodpecker/tasks/retire-local-agent.yml` in a root-owned Ansible play
targeting only the Whiteale head. The task file is idempotent and can also
run on a host where the old service or watchdog was never installed.

First drain the direct agent through CI and stop its service. Retirement
refuses to proceed if the agent is still running, avoiding an admission race.
It also refuses to proceed while `wp_` build containers or `agar-e2e-`
Compose projects run on the head, and rechecks after stopping admission.
It retains the watchdog if that check fails. Drain existing builds before
converging; inspect and remove only their owned test stacks.
The existing Slurm pool timer is enabled and started if installed.

Run `bash scripts/verify-slurm-only-ci.sh whiteale.fiehnlab.ucdavis.edu`
for the explicit live smoke test; it is intentionally outside offline CI.
On 2026-12-08 the real retirement play was reapplied with zero changes, a
manual agent start was blocked by the guard, and a real BusyBox container
on Slurm job 9937 was verified inside its allocation cgroup on kvm-node-3
(4 logical CPUs, 8 GiB). The test container was removed.
