#!/bin/bash
#SBATCH --job-name=ecr-pull
#SBATCH --partition=compute
#SBATCH --output=/scratch/%u/ecr-pull-%j.out
# Requires a prior `ecr-login` on the head (token in BeeGFS $HOME, spec §5.5)
. /etc/profile.d/ecr.sh 2>/dev/null || true
: "${ECR_ACCOUNT:?}" "${ECR_REGION:?}"
img="docker://${ECR_ACCOUNT}.dkr.ecr.${ECR_REGION}.amazonaws.com/cfb:latest"
apptainer pull --force "/tmp/ecr-test.sif" "$img"
apptainer inspect /tmp/ecr-test.sif
