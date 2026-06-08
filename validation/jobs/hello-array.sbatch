#!/bin/bash
#SBATCH --job-name=hello-array
#SBATCH --partition=compute
#SBATCH --array=1-16
#SBATCH --output=/scratch/%u/hello-array-%A_%a.out
echo "task ${SLURM_ARRAY_TASK_ID} on $(hostname) tmp=$(df -h /tmp | tail -1)"
sleep 10
