# Validation drills (spec §8) — procedures + results log

Run after Task 21 setup; record output snippets under each drill.

**One-time setup per user** (Slurm does not create `--output` directories):
`mkdir -p /scratch/$USER`

## 1. Provisioning smoke
`sinfo` on head → booted node shows `idle`. Result: ____

## 2. Auth/sched integration
`srun -N1 hostname && sacct -X --format=JobID,JobName,State | tail -3` → COMPLETED. Result: ____

## 3. Array job
`sbatch validation/jobs/hello-array.sbatch` → `sacct -j <id> | grep -c COMPLETED` ≥ 16. Result: ____

## 4. MPI job
1. Build + stage the binary (on head): `module load gnu13 openmpi5 && make -C validation/src && cp validation/src/mpi_hello /scratch/$USER/`
2. Submit: `sbatch validation/jobs/mpi-hello.sbatch`
3. Check: output has `rank 0/24` … on **two distinct hostnames**.
Result: ____

## 5. Container job
`ecr-login && sbatch validation/jobs/ecr-pull.sbatch` → `apptainer inspect` output present. Result: ____

## 6. Storage mount
`beegfs-ctl --listnodes --nodetype=meta && beegfs-ctl --listnodes --nodetype=storage`
→ 2 meta + 2 storage nodes. `touch /home/$USER/x` from a job; `ls` it on head. Result: ____

## 7. Storage throughput
`sbatch validation/jobs/beegfs-throughput.sbatch` → sum of 4 concurrent streams
meaningfully exceeds one stream run alone (striping works). If the job fails with "Invalid argument", O_DIRECT is unsupported on this BeeGFS client build — drop `oflag=direct` from the sbatch and resubmit. Check the `node:` lines across the output files to confirm tasks spread across nodes. Result: ____

## 8. Storage HA failover (the no-SPOF proof)
1. Start a long writer job: `srun -p compute bash -c 'dd if=/dev/zero of=/scratch/$USER/ha.dat bs=1M count=20000 conv=fsync'`
2. Mid-write, hard-stop kvm-node-11 (IPMI power off).
3. Expect: job completes; `beegfs-ctl --listtargets --nodetype=storage --state` shows
   the dead node's targets `Offline` but buddy group still serving (`needs-resync` on return).
4. Power node-11 back on; wait; state returns `Online/Good` (self-heal). Result: ____

## 9. Update drill (one-image model)
1. `wwctl container exec rocky9 -- dnf -y install htop` (auto-rebuilds image)
2. `scontrol reboot nextstate=resume kvm-node-8`
3. After reboot: `srun -w kvm-node-8 command -v htop` → `/usr/bin/htop`. Result: ____

## 10. Rebuild drill (node is cattle)
1. On kvm-node-8: `wipefs -a /dev/nvme0n1 && systemctl poweroff` (simulate disk loss)
2. Power on (PXE) — ignition recreates swap+scratch, node returns with **no manual steps**.
3. `sinfo` shows it `idle`. Result: ____
