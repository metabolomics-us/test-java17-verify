#!/bin/bash
#SBATCH --job-name=beegfs-bw
#SBATCH --partition=compute
#SBATCH --array=1-4
#SBATCH --output=/scratch/%u/beegfs-bw-%A_%a.out
# up to 4 array tasks writing 4 GiB each — check output for hostnames to confirm cross-node spread
# (striping across both storage targets, spec §8)
echo "node: $(hostname)"
out=/scratch/$USER/bw-test-${SLURM_ARRAY_TASK_ID}.dat
# O_DIRECT through the BeeGFS client is kernel-version dependent; if dd fails with
# "Invalid argument", drop oflag=direct and resubmit (see drills.md drill 7).
dd if=/dev/zero of="$out" bs=1M count=4096 oflag=direct conv=fsync 2>&1 | tail -1
rm -f "$out"
