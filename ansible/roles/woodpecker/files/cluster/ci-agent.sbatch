#!/bin/bash
#SBATCH --job-name=iw-ci-agent
#SBATCH --output=/home/wohlgemuth/woodpecker/logs/agent-%j.out
#SBATCH --partition=compute
#SBATCH --nodes=1
#SBATCH --cpus-per-task=24
# FOUR HOURS, not two.
#
# An agent is not ephemeral in practice: WOODPECKER_MAX_WORKFLOWS is a
# CONCURRENCY cap, not a lifetime one, so an agent keeps taking work
# until its walltime ends. At two hours, agents started at 10:23 expired
# at 12:23 in the middle of go-modules shards that had been running for
# half an hour, and the pipeline was left with workflows marked running
# and no agent behind them.
#
# The go-modules suite is the constraint: its slowest shard has taken 45
# minutes, and a pipeline can queue behind other work before it starts.
#SBATCH --time=04:00:00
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

# THE OPERATOR'S MAVEN SETTINGS, staged into this job's HOME.
#
# wcmc cannot resolve its dependencies from its POM alone: three of the
# repositories it names are retired, and the artifacts that survive live
# in the Fiehnlab Nexus, which the POM mentions only under
# distributionManagement. The settings carry the one mirror that makes
# the whole thing work -- external:* pointed at the gose group, which
# proxies Central and serves the internal artifacts.
#
# Bound over Maven's GLOBAL settings, not dropped in $HOME/.m2.
#
# Woodpecker builds a clean environment for every step, so HOME inside a
# step is not this job's HOME -- the same reason the git credential is
# bound at /etc/gitconfig rather than ~/.gitconfig. A settings.xml staged
# into $HOME is simply never read, and the symptom is silent: Maven falls
# back to the POM's own repositories and fails on a retired one,
#
#   spring-releases (https://repo.spring.io/libs-release): 401
#
# with nothing anywhere saying the settings were ignored. The tell is
# zero downloads from the Nexus mirror.
#
# /usr/share/maven/conf/settings.xml is read whatever HOME is.
#
# IT CONTAINS NEXUS CREDENTIALS. Mode 600, in a directory that dies with
# the allocation, and never written anywhere shared. Note that pipeline
# steps run inside this container and can therefore read it: that is the
# same trust boundary the agent secret already sits behind, and it holds
# only while every commit CI builds is trusted.
M2_BIND=""
if [ -f "$D/m2-settings.xml" ]; then
    cp "$D/m2-settings.xml" "$HOME/m2-settings.xml"
    chmod 600 "$HOME/m2-settings.xml"
    M2_BIND="$HOME/m2-settings.xml:/usr/share/maven/conf/settings.xml"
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
        ${M2_BIND:+--bind "$M2_BIND"} \
        "$IW_CI_IMAGE" "$D/bin/woodpecker-agent"
else
    exec "$D/bin/woodpecker-agent"
fi
