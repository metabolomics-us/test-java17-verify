#!/bin/bash
#SBATCH --job-name=iw-ci-agent
#SBATCH --output=/home/wohlgemuth/woodpecker/logs/agent-%j.out
#SBATCH --partition=compute
#SBATCH --nodes=1
#SBATCH --cpus-per-task=24
#SBATCH --time=02:00:00
#
# One ephemeral Woodpecker agent: runs a single workflow, then exits and
# lets the allocation end.
#
# THE JOB NAME IS LOAD-BEARING. The dispatcher counts jobs by this exact
# name to decide whether more are needed, and a generic name would both
# miscount and expose these to another fleet's reaper -- which has
# cancelled jobs on this cluster before.
#
# --time must exceed the longest workflow. A walltime that expires
# mid-build kills the run with no useful error, and this cluster has
# already lost a long-running service exactly that way.
set -euo pipefail

D=/home/wohlgemuth/woodpecker
. "$D/agent.env"

# Node-local nvme, not beegfs. A cargo target directory is hundreds of
# thousands of small files and every metadata operation on a network
# filesystem is a round trip.
export CARGO_TARGET_DIR=/tmp/woodpecker-cache/${SLURM_JOB_ID:-0}/target
export CARGO_HOME=/tmp/woodpecker-cache/cargo
mkdir -p "$CARGO_TARGET_DIR" "$CARGO_HOME"

export WOODPECKER_SERVER WOODPECKER_AGENT_SECRET WOODPECKER_HEALTHCHECK
# Reaches the steps, which are child processes of this agent.
export GITHUB_TOKEN
export WOODPECKER_GRPC_SECURE=true
export WOODPECKER_GRPC_VERIFY=true
export WOODPECKER_BACKEND=local
export WOODPECKER_MAX_WORKFLOWS=1
# Exit after one workflow, so the allocation ends with the work.
export WOODPECKER_AGENT_SINGLE_WORKFLOW=true
# Empty config path: stateless, unregisters on termination. Without it
# every dispatched agent leaves a phantom in the server's agent list.
export WOODPECKER_AGENT_CONFIG_FILE=""
export WOODPECKER_AGENT_LABELS="${IW_CI_LABELS:-platform=linux/amd64}"

# A HOME of this job's own. The submitting user's ~/.gitconfig carries
#   [url "git@github.com:"] insteadOf = https://github.com/
# which silently rewrites every HTTPS clone to SSH: the clone plugin
# writes an HTTPS netrc, git swaps the transport, and the fetch fails
# having printed nothing about either. A private HOME also stops
# concurrent agents overwriting one another's ~/.netrc on shared beegfs.
export HOME=/tmp/woodpecker-home-${SLURM_JOB_ID:-0}
mkdir -p "$HOME"

# The forge credential as a SYSTEM git config, bound into the container.
#
# Woodpecker builds a clean environment for every step AND gives each one
# its own HOME, so neither an exported variable nor ~/.netrc in the job's
# home is visible to a step. /etc/gitconfig is: git reads it whatever the
# environment and whatever HOME happens to be, and apptainer can bind a
# file over it even though the image is read-only.
#
# Both files live in this job's private directory and die with the
# allocation, so the credential is never written anywhere shared.
GIT_CRED_DIR="$HOME/gitcred"
mkdir -p "$GIT_CRED_DIR"
umask 077
if [ -n "${GITHUB_TOKEN:-}" ]; then
    printf 'https://x-access-token:%s@github.com\n' "$GITHUB_TOKEN" \
        > "$GIT_CRED_DIR/credentials"
    cat > "$GIT_CRED_DIR/gitconfig" <<'GITCFG'
[credential]
	helper = store --file=/etc/woodpecker-git-credentials
GITCFG
    chmod 600 "$GIT_CRED_DIR/credentials"
    chmod 644 "$GIT_CRED_DIR/gitconfig"
fi

cd "$(mktemp -d /tmp/woodpecker-work-XXXXXX)"

if [ -n "${IW_CI_IMAGE:-}" ] && [ -f "$IW_CI_IMAGE" ]; then
    # The agent itself runs inside the image, so every step it executes
    # is inside it too -- one container per workflow, not per step.
    #
    # NOT --cleanenv: that discards everything exported above, after
    # which the agent dials :443 in plaintext and reports "frame too
    # large, note that the frame header looked like an HTTP/1.1 header".
    #
    # --home rather than the exported HOME alone: apptainer sets HOME
    # itself and overrides the job script.
    #
    # The CI directory is bound explicitly because --home stops apptainer
    # binding the real home, and the agent binary lives under it on
    # beegfs. Binding only this, rather than all of /home, keeps other
    # users' homes out of a container that runs pipeline code.
    exec apptainer exec \
        --home "$HOME" \
        --env-file "$D/agent.env" \
        --bind /tmp:/tmp \
        --bind "$D" \
        --bind "$GIT_CRED_DIR/gitconfig:/etc/gitconfig" \
        --bind "$GIT_CRED_DIR/credentials:/etc/woodpecker-git-credentials" \
        "$IW_CI_IMAGE" "$D/bin/woodpecker-agent"
else
    exec "$D/bin/woodpecker-agent"
fi
