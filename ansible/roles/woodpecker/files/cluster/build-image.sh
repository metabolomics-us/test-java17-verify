#!/bin/bash
# Build the CI image on a compute node, not the head.
#
# The head has 15G free on / and apptainer needs room for the layer cache
# and mksquashfs scratch; it fails there with "Bug in orderer", which
# reads like a squashfs defect and is really no space. The nodes have
# 855G of local nvme.
set -euo pipefail
D=/home/wohlgemuth/woodpecker
export APPTAINER_TMPDIR=/tmp/apptainer-tmp-$$
# THE SHARED CACHE, not a private one.
#
# The base image comes from Docker Hub, and the compute nodes egress
# through one NAT address, so a private cache means a cold pull on every
# build and this, sooner or later:
#
#   FATAL: conveyor failed to get: GET .../library/rust/manifests/
#   1.91-bookworm: TOOMANYREQUESTS: You have reached your unauthenticated
#   pull rate limit.
#
# prewarm-testdb-images.sh populates this from the HEAD node, which has
# its own public address and is not behind that NAT. Only TMPDIR is
# private and removed on exit; the cache is deliberately kept.
export APPTAINER_CACHEDIR=/home/wohlgemuth/woodpecker/apptainer-cache
mkdir -p "$APPTAINER_TMPDIR" "$APPTAINER_CACHEDIR"
trap "rm -rf $APPTAINER_TMPDIR" EXIT

apptainer build --fakeroot /tmp/ci.sif "$D/images/ci.def"
# The %test section is the gate: an image missing a tool must not be
# published, or every pipeline using it fails one step at a time.
apptainer test /tmp/ci.sif
# PUBLISH BY RENAME, never `cp`.
#
# Agents are long-lived Slurm jobs holding this SIF open, and a pipeline
# can run for well over an hour. `cp` rewrites the file in place,
# underneath every one of them -- the running container's image changes
# beneath it mid-step. A rename swaps the directory entry atomically and
# leaves the old inode alive for whoever still has it open, so running
# pipelines finish against the image they started with and only the next
# agent picks up the new one.
#
# Same filesystem as the destination, or rename degrades to a copy.
cp /tmp/ci.sif "$D/images/.ci.sif.new"
mv -f "$D/images/.ci.sif.new" "$D/images/ci.sif"
rm -f /tmp/ci.sif
ls -lh "$D/images/ci.sif"
