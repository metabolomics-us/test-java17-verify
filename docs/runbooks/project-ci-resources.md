# Per-project Docker CI resources

Each repository has one Slurm CPU/RAM budget **per allocation**. One
allocation still runs exactly one workflow, then exits, and all nested Docker
builds and service containers stay inside it. Up to `max_agents_per_project`
allocations of the same repository run in parallel (each with its own private
rootless Docker daemon and the repository's cpus/memory), so one busy repository
does not queue behind itself. Pending, running and completing allocations and
running workflows on untracked agents all count against that limit. The role
default is 1 (the old behaviour); the cluster `head.yml` sets 3, so a repository
may use at most 3 x its budget at once.

Per repository the dispatcher starts
`min(pending - idle allocations, max_agents_per_project - occupied)` new
allocations, oldest pending workflow first. `max_projects` still caps the number
of distinct repositories that hold allocations at once (a repository that already
holds one may grow to its own limit), so the worst case is
`max_projects x max_agents_per_project` allocations.

Configure the cluster Ansible `group_vars/head.yml`:

```yaml
woodpecker_project_ci: true
woodpecker_project_ci_defaults: {cpus: 4, memory_mib: 8192}
woodpecker_project_ci_resources:
  metabolomics-us/RTQC_v1:
    cpus: 8
    memory_mib: 16384
    max_agents_per_project: 2   # optional per-repository override
woodpecker_project_ci_max_agents_per_project: 3   # global value
```

The override above is an example, not the installed default. Omitted projects
receive 4 logical CPUs and 8192 MiB. CPU counts must be positive and even on
this SMT/core-scheduled pool. Current operator ceilings are 24 logical CPUs
and 55296 MiB per project; at most two projects (`woodpecker_project_ci_max_projects`) are allocated concurrently.
These ceilings are configurable in the role defaults. Compute nodes are
scheduled normally by Slurm; the controller runs no CI jobs and the earlier
50% head-resource policy is not consumed by this pool.

Keep `labels: {backend: docker}` in workflow YAML. The server supplies the
repository identity; project agents require that exact repository label.
No resource labels are necessary in individual steps or workflows.
Changing Ansible policy affects future allocations, not an already running
build. Invalid or above-ceiling policies fail validation before installation.

`wpci-project-dispatch.timer` checks pending work every minute. It submits
`wpci-whiteale-project` jobs into partition `low` (the lowest PriorityTier, so
CI waits behind other users' jobs; no preemption) and, while it exists, into the
`woodpecker_project_ci_reservation` reservation (default `""`, none, since 2026-12-10).
At each submission the dispatcher runs `scontrol show reservation <name>`: if
the reservation exists it passes `--reservation`; if it does not, it logs
`reservation <name> does not exist; submitting without a reservation` and
submits without it. If scontrol gives no clear answer, nothing is submitted.
An empty `woodpecker_project_ci_reservation: ""` disables the reservation.

### Removing the whiteale-ci-share reservation (no nodes reserved for CI)

The reservation was created by hand and is not in this repo. Slurm denies
`scontrol delete reservation` while any job is associated with it, and ending
it early (EndTime) kills its running jobs (`ResvOverRun = 0`). So, without
killing anything:

1. As root on whiteale, let CI's user (already on the reservation's Users list) use
   it without requesting it: `scontrol update ReservationName=whiteale-ci-share Flags+=MAGNETIC`
   (staged as `~/.wpci-resv-open.sh`). Opening it to everyone is not possible on
   Slurm 25.11: on an existing allow-list, `Users=-name` means "remove name" and
   fails with "Invalid user id", and there is no accounting to allow by account.
   Other users stay off these nodes until step 3.
2. Merge and apply `woodpecker_project_ci_reservation: ""` and a
   woodpecker-slurm pin whose pools carry no `--reservation` (#54 or later).
3. Delete it once `squeue -R whiteale-ci-share` is empty: as root,
   `scontrol update ReservationName=whiteale-ci-share Flags-=MAGNETIC`, wait
   for its jobs to finish, then `scontrol delete reservation=whiteale-ci-share`.

Pending, running and completing allocations and
running workflows on untracked agents all count against that limit. The role
default is 1 (the old behaviour); the cluster `head.yml` sets 3, so a repository
may use at most 3 x its budget at once.

Per repository the dispatcher starts
`min(pending - idle allocations, max_agents_per_project - occupied)` new
allocations, oldest pending workflow first. `max_projects` still caps the number
of distinct repositories that hold allocations at once (a repository that already
holds one may grow to its own limit), so the worst case is
`max_projects x max_agents_per_project` allocations.

Configure the cluster Ansible `group_vars/head.yml`:

```yaml
woodpecker_project_ci: true
woodpecker_project_ci_defaults: {cpus: 4, memory_mib: 8192}
woodpecker_project_ci_resources:
  metabolomics-us/RTQC_v1:
    cpus: 8
    memory_mib: 16384
    max_agents_per_project: 2   # optional per-repository override
woodpecker_project_ci_max_agents_per_project: 3   # global value
```

The override above is an example, not the installed default. Omitted projects
receive 4 logical CPUs and 8192 MiB. CPU counts must be positive and even on
this SMT/core-scheduled pool. Current operator ceilings are 24 logical CPUs
and 55296 MiB per project; at most two projects (`woodpecker_project_ci_max_projects`) are allocated concurrently.
These ceilings are configurable in the role defaults. Compute nodes are
scheduled normally by Slurm; the controller runs no CI jobs and the earlier
50% head-resource policy is not consumed by this pool.

Keep `labels: {backend: docker}` in workflow YAML. The server supplies the
repository identity; project agents require that exact repository label.
No resource labels are necessary in individual steps or workflows.
Changing Ansible policy affects future allocations, not an already running
build. Invalid or above-ceiling policies fail validation before installation.

`wpci-project-dispatch.timer` checks pending work every minute. It submits
`wpci-whiteale-project` jobs into partition `low` (the lowest PriorityTier, so
CI waits behind other users' jobs; no preemption) and, while it exists, into the
`woodpecker_project_ci_reservation` reservation (default `""`, none, since 2026-12-10).
At each submission the dispatcher runs `scontrol show reservation <name>`: if
the reservation exists it passes `--reservation`; if it does not, it logs
`reservation <name> does not exist; submitting without a reservation` and
submits without it. If scontrol gives no clear answer, nothing is submitted.
An empty `woodpecker_project_ci_reservation: ""` disables the reservation.

### Removing the whiteale-ci-share reservation (no nodes reserved for CI)

The reservation was created by hand and is not in this repo. Order:

1. Merge and apply this change (head role for `slurm.conf`, woodpecker role for
   the dispatcher). The dispatcher now tolerates the reservation being absent.
2. As root on whiteale: `scontrol delete reservation=whiteale-ci-share`, then
   `scontrol reconfigure` (picks up the `PriorityTier` change in `slurm.conf`).
3. Follow-up PR: set `woodpecker_project_ci_reservation: ""` in
   `ansible/roles/woodpecker/defaults/main.yml` and apply.
Pending, running and completing allocations all count toward the project
budget. Queue or scheduler errors stop submission. An uncertain `sbatch`
result leaves a `submission-uncertain` marker in the configured state directory;
reconcile scheduler jobs before removing that marker. Never delete it blindly.

The role stops replenishing the old generic Docker pool but does not cancel
its running allocations. Project scheduling waits until those jobs finish,
so the two paths cannot allocate the same project's budget simultaneously.
The direct head agent remains disabled. Each project allocation is bounded by its Slurm walltime. Container absence
is not used as an idle signal: an already-claimed job may be pulling an image.

The role uses the existing protected dispatcher credentials and worker
configuration; it does not render, copy or print credentials. The canonical
runner sources are `network/services/woodpecker-slurm/bin`; the role vendors
those two files so the original Slurm Ansible repository can deploy them too.
The network asset test checks the vendored copies against the canonical files.

Verify `systemctl is-active wpci-project-dispatch.timer`, inspect the project
names/resource requests with `squeue`, and inspect the allocation cgroup's
`memory.max` and `cpuset.cpus.effective` together with its agent's exact repo
filter. A Docker container must be inside the same Slurm allocation subtree.

## Verification on 2026-12-08

The runner syntax checks and all 126 regression tests passed inside a real
Slurm allocation on Whiteale. Test allocation 10283 requested 2 logical CPUs
and 4096 MiB; its project-filtered agent and a real Docker container were
verified in the same cgroup with CPU set `8,20` and `memory.max=4294967296`.
The test agent used a synthetic repository filter, executed no production
workflow, and its short-lived allocation ended. A real project-scoped allocation subsequently completed WCMC lab-board
pipeline 6 successfully. The generic worker was paused for new assignments,
its existing Agar workload charged to Agar, and the idle legacy allocation
stopped only after CI reported zero active workflows and Docker reported
zero running containers. No active build was canceled.

Disabling project CI stops and synchronizes its submission service. It does
not cancel running allocations or automatically restore the generic pool.
Rollback requires explicitly draining project allocations before removing
the generic service start guard. Dispatcher locks and uncertainty markers
live on the controller at `/var/lib/woodpecker-project-ci`, separate from
shared job output. Cgroups provide resource accounting for these trusted CI
repositories; they are not an adversarial multi-tenant isolation boundary.

The initial PR gates failed at checkout because the `metabolomics-us` read
credential returned HTTP 401 in both runtime and the authoritative vault.
A replacement read credential was subsequently validated against repository
contents on GitHub (HTTP 200 for network and fiehnlab-slurm-cluster), installed
in the protected runtime files, and encrypted into both Ansible vaults. The
vault update was round-trip verified to change only that owner's credential.
Required CI gates must still pass; authentication repair is not a gate bypass.

## Bootstrap image cache

Workers verify and load a root-owned SHA256-checked archive before starting the
containment probe. The archive contains the pinned public BusyBox probe and
Git clone plugin images. It is exported once from the controller's existing
Docker image cache; a cold controller must first have those exact pinned images
available. No build runs on the controller. Each worker still has its own
rootless daemon and Slurm cgroup. The archive never contains CI credentials.
This avoids repeated Docker Hub bootstrap pulls and HTTP 429 startup failures.
Archive checks fail closed, and ordinary workflow images retain normal pulling
behavior. Export is serialized and atomic; changed pins create a new archive.
A root-owned verification receipt binds the original archive checksum to its
pinned images. Reuse checks that receipt before publishing the checksum;
receiptless archives are fully verified before adoption.
