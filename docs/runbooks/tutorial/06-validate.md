# Step 06: Validate the Cluster

**Run from: head**

With all nodes provisioned and storage up, run the validation suite to confirm the full
stack is working end-to-end: Slurm scheduling, BeeGFS mounts, MPI multi-node jobs, and
the automated health check.

## 1. Confirm node count

```bash
# Run from: head
sinfo
```

Expected: 8 compute nodes idle across the three partitions. The head itself is not a
compute node — sinfo will show exactly 8 nodes, not 11.

```
PARTITION AVAIL  TIMELIMIT   NODES  STATE NODELIST
compute*     up 30-00:00:00      8   idle kvm-node-[1,3-9]
mpi          up 30-00:00:00      7   idle kvm-node-[1,3-8]
bigmem       up 30-00:00:00      1   idle kvm-node-9
```

If any nodes are missing or show `down`, resolve them before continuing (see
`docs/runbooks/operations.md` and `08-repair.md`).

## 2. One-time job output directory setup

Slurm does not create `--output` directories automatically. Create the scratch dir once:

```bash
# Run from: head
mkdir -p /scratch/$USER
```

## 2b. Compile the MPI test binary

`mpi-hello.sbatch` runs a pre-compiled `/scratch/$USER/mpi_hello`; build it once from the head using
the OpenMPI toolchain from the shared `/opt/ohpc/pub` (BeeGFS), then copy it into scratch:

```bash
# Run from: head
module load gnu13 openmpi5
make -C validation/src                 # mpicc -O2 -o mpi_hello mpi_hello.c
cp validation/src/mpi_hello /scratch/$USER/mpi_hello
```

## 3. Submit the validation jobs

The validation jobs live in `validation/jobs/`. Submit all three:

```bash
# Run from: head

# Array job — 16 tasks across compute nodes
sbatch validation/jobs/hello-array.sbatch

# BeeGFS throughput — 4 concurrent streams writing to /scratch
sbatch validation/jobs/beegfs-throughput.sbatch

# MPI hello world — spans at least 2 nodes
sbatch validation/jobs/mpi-hello.sbatch
```

## 4. Monitor and verify job completion

```bash
# Run from: head

# Watch queue
watch -n5 squeue

# Check accounting once jobs finish
sacct -X --format=JobID,JobName,Partition,State,ExitCode | tail -10
```

All three jobs must complete with `State=COMPLETED` and `ExitCode=0:0`.

### hello-array check

```bash
# Run from: head
sacct -j <array-job-id> | grep -c COMPLETED
# Must be >= 16
```

### beegfs-throughput check

```bash
# Run from: head
# Check the output file for throughput numbers from all 4 streams
ls /scratch/$USER/beegfs-throughput*.out 2>/dev/null || ls /tmp/beegfs-*.out 2>/dev/null
# The combined write rate should significantly exceed a single-stream rate (striping works)
```

If the job fails with `Invalid argument`, `O_DIRECT` is unsupported on this BeeGFS
client build — edit the sbatch to remove `oflag=direct` from the `dd` command and resubmit.

### mpi-hello check

```bash
# Run from: head
cat /scratch/$USER/mpi-hello*.out
# Must show ranks from at least 2 distinct hostnames, e.g.:
# Hello from rank 0 of 24 on kvm-node-1
# Hello from rank 12 of 24 on kvm-node-3
```

## 5. Run the automated health check

```bash
# Run from: head
cd /root/cluster/ansible
ansible-playbook playbooks/health-check.yml
```

This playbook snapshots all node states, classifies each one, auto-resumes nodes that
are safely resumable (e.g. drained with no active jobs), and exits non-zero if any node
needs manual attention. A clean cluster exits 0 with:

```
TASK [Report unremediated nodes and fail if any] *******
ok: [kvm-node-12] => {
    "msg": "All nodes healthy or auto-remediated."
}
```

## 6. Verify CVMFS modules

CVMFS mounts the UC Davis HPCCF module stack (`hpc.ucdavis.edu`) on the head and all
compute nodes. Verify the head mount, then confirm modules are visible inside a Slurm job.

```bash
# Run from: head

# Head: probe the CVMFS repo directly
cvmfs_config probe hpc.ucdavis.edu
# Expected: Probing /cvmfs/hpc.ucdavis.edu... OK

# Compute: probe via srun (tests that the premount service ran at boot)
srun -N1 --chdir=/tmp cvmfs_config probe hpc.ucdavis.edu
# Expected: Probing /cvmfs/hpc.ucdavis.edu... OK

# Verify conda modules are visible in a job (srun uses a non-login shell,
# so force a login shell -l to source /etc/profile.d/*.sh in this one-off check —
# this must run all of profile.d in its real alphabetical order, not name files
# explicitly, or it can mask MODULEPATH-clobbering bugs between scripts)
srun -N1 --chdir=/tmp bash -lc 'module avail 2>&1' | grep -c conda
# Expected: > 0 (several hundred conda/* modules available)
```

> **Note:** Interactive users submitting jobs from an SSH login session inherit `MODULEPATH`
> from their shell — they do not need to force a login shell manually. The `-l` flag above
> is only needed for the bare `srun` test here.

> **Caveat — spack `python` (and similar) fails with a GLIBC error:** the `spack/*`
> modules under `linux-ubuntu22.04-x86_64_v3` were built on Ubuntu 22.04 (glibc 2.35).
> This cluster runs Rocky Linux 9 (glibc 2.34) on every node, including the head, so
> spack binaries that need glibc symbols newer than 2.34 fail with e.g.
> `GLIBC_2.35 not found`. There's no safe fix — backporting glibc on Rocky risks the
> whole OS. Use the `conda/*` side of the stack instead:
> `module load conda/base/latest` gives a working Python (conda-forge builds target
> an older, portable glibc baseline). Hundreds of app-specific `conda/*` modules
> (e.g. `conda/pytorch/2.5.1`) work the same way.

CVMFS also mounts `oasis.opensciencegrid.org` (OSG's software distribution) on the head
only — no compute-node mount, no Lmod module integration (it's just browsable software
under `/cvmfs/oasis.opensciencegrid.org/<vo>/...`, not a modulefiles tree).

```bash
# Run from: head
cvmfs_config probe oasis.opensciencegrid.org
# Expected: Probing /cvmfs/oasis.opensciencegrid.org... OK
```

## 7. Verify BeeGFS HA

This is the no-single-point-of-failure proof. See `docs/runbooks/drills.md` drill #8 for
the full procedure. Summary:

```bash
# Run from: head

# Start a long write job
srun -p compute bash -c 'dd if=/dev/zero of=/scratch/$USER/ha.dat bs=1M count=5000 conv=fsync' &

# While it runs, hard-stop one storage node (from a second terminal on the workstation):
# ipmitool -I lanplus -H 192.168.40.29 -U <user> -E chassis power off

# The dd job should complete. After bringing node-10 back up:
beegfs-ctl --listtargets --nodetype=storage --state
# Node-10's targets show "needs-resync" → self-heal completes within minutes → "Online/Good"
```

## 8. Check monitoring

Grafana is bound to `192.168.5.31:3000`. Access it via SSH tunnel from your workstation:

```bash
# Run from: workstation
ssh -L 3000:192.168.5.31:3000 root@128.120.143.172
```

Then open `http://localhost:3000` in a browser. See `docs/runbooks/monitoring.md` for
dashboard descriptions and alert thresholds.

## End state

A fully validated cluster has:
- All 8 compute nodes idle in `sinfo`.
- All three validation jobs completed (`sacct` shows COMPLETED).
- `ansible-playbook playbooks/health-check.yml` exits 0.
- BeeGFS targets `Online/Good` (`beegfs-ctl --listtargets --state`).
- `cvmfs_config probe hpc.ucdavis.edu` exits 0 on head and via `srun`.
- Grafana dashboards showing live metrics from all nodes.

The cluster is ready for production use. Proceed to `07-lifecycle.md` for day-2
operations, or `08-repair.md` for repair procedures.
