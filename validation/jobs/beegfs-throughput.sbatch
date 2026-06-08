#!/bin/bash
#SBATCH --job-name=beegfs-bw
#SBATCH --partition=compute
#SBATCH --array=1-4
#SBATCH --output=/scratch/%u/beegfs-bw-%A_%a.out
# 4 nodes writing 4 GiB each — aggregate should exceed a single stream
# (striping across both storage targets, spec §8)
out=/scratch/$USER/bw-test-${SLURM_ARRAY_TASK_ID}.dat
dd if=/dev/zero of="$out" bs=1M count=4096 oflag=direct conv=fsync 2>&1 | tail -1
rm -f "$out"
