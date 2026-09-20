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
export APPTAINER_CACHEDIR=/tmp/apptainer-cache-$$
mkdir -p "$APPTAINER_TMPDIR" "$APPTAINER_CACHEDIR"
trap "rm -rf $APPTAINER_TMPDIR $APPTAINER_CACHEDIR" EXIT

apptainer build --fakeroot /tmp/ci.sif "$D/images/ci.def"
# The %test section is the gate: an image missing a tool must not be
# published, or every pipeline using it fails one step at a time.
apptainer test /tmp/ci.sif
cp /tmp/ci.sif "$D/images/ci.sif"
rm -f /tmp/ci.sif
ls -lh "$D/images/ci.sif"
