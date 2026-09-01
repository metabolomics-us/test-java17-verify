#!/usr/bin/env bash
#
# spack-rebuild-slurm.sh — bump this cluster's Slurm to a new version and
# roll it out cluster-wide, matching hive's version whenever it moves.
# Encodes the sequence proven by hand for 26-05-1-1 (docs/superpowers/plans/
# 2026-08-19-slurm-spack-version-parity.md, Tasks 3/4/7): stage the Spack
# build, cut over the controller, rebuild the compute image, roll the nodes.
#
# Run FROM THE HEAD, as root, from /root/cluster.
#
# VERSION is Spack's dash-separated form of the upstream SchedMD git tag
# (e.g. "26-11-1-1" for slurm-26-11-1-1), NOT the dotted release name
# `slurmctld -V` prints (e.g. "26.11.1") -- Spack's slurm package.py doesn't
# resolve the dotted form (see ansible/group_vars/all/main.yml and
# docs/runbooks/slurm-spack-build-notes.md §2).
#
# Usage: ./scripts/spack-rebuild-slurm.sh 26-11-1-1
set -euo pipefail

VERSION="${1:?usage: $0 <slurm version, Spack dash form e.g. 26-11-1-1 -- NOT the dotted release name>}"
[[ "$VERSION" =~ ^[0-9]+-[0-9]+-[0-9]+-[0-9]+$ ]] || {
  echo "ERROR: '$VERSION' isn't Spack's dash-separated form (expected e.g. 26-11-1-1)." >&2
  echo "Use the dash form, not the dotted release name (e.g. 26.11.1) -- see the header comment." >&2
  exit 1
}
REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"

echo "=== Bumping slurm_spack_version to $VERSION in ansible/group_vars/all/main.yml ==="
sed -i "s/^slurm_spack_version: .*/slurm_spack_version: \"$VERSION\"/" \
  "$REPO_ROOT/ansible/group_vars/all/main.yml"
grep -q "slurm_spack_version: \"$VERSION\"" "$REPO_ROOT/ansible/group_vars/all/main.yml" \
  || { echo "ERROR: failed to update slurm_spack_version" >&2; exit 1; }

echo "=== Staging the $VERSION build (safe, additive -- does not touch the live controller) ==="
( cd "$REPO_ROOT/ansible" && ansible-playbook site.yml --tags head )

echo
echo "Staged build complete. This is the point of no easy return: the next"
echo "step stops the live slurmctld/slurmdbd and cuts over to $VERSION."
echo "Confirm no critical jobs are mid-submission (running jobs are safe --"
echo "they're supervised by slurmd, independent of controller uptime)."
read -r -p "Proceed with the live cutover to Slurm $VERSION? [y/N] " reply
[ "$reply" = "y" ] || [ "$reply" = "Y" ] || { echo "Aborted before cutover."; exit 1; }

echo "=== Cutting over the controller to $VERSION ==="
( cd "$REPO_ROOT/ansible" && ansible-playbook playbooks/cutover-slurm-spack.yml -e confirm=yes )

echo "=== Rebuilding the compute image with the matching slurmd ==="
( cd "$REPO_ROOT/ansible" && ansible-playbook site.yml --tags image )

echo
echo "Image rebuilt. Rolling the compute nodes now applies it -- Slurm only"
echo "tolerates one version of controller/worker skew, so do this promptly."
read -r -p "Roll all compute nodes now? [y/N] " reply2
[ "$reply2" = "y" ] || [ "$reply2" = "Y" ] || { echo "Cutover done; roll nodes manually with ./scripts/rolling-reboot-compute.sh when ready."; exit 0; }

"$REPO_ROOT/scripts/rolling-reboot-compute.sh"

echo "=== Slurm $VERSION rollout complete cluster-wide ==="
