#!/bin/bash
#SBATCH --job-name=mpi-hello
#SBATCH --partition=mpi
#SBATCH --nodes=2
#SBATCH --ntasks-per-node=12
#SBATCH --exclusive
#SBATCH --output=/scratch/%u/mpi-hello-%j.out
module load gnu13 openmpi5
srun --mpi=pmix /scratch/$USER/mpi_hello
