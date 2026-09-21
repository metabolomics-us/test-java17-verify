#!/bin/bash
# Pre-warm the SHARED Apptainer cache that CI reads.
#
# Two separate problems, one cure.
#
# 1. RATE LIMIT. go-modules' test harness starts its own fixture services
#    per package by pulling images from Docker Hub. Six CI shards run on
#    six nodes, and the cluster egresses through ONE NAT address, so
#    Docker Hub's anonymous allowance is shared by every node:
#
#      FATAL: TOOMANYREQUESTS: You have reached your unauthenticated pull
#      rate limit.
#
#    The same limit stops an image build fetching its own base layer.
#
# 2. SIF CONVERSION. Even with quota, turning OCI layers into a SIF on a
#    compute node is the slow and fragile step, and it fails there in
#    ways it does not on the head:
#
#      FATAL: while creating squashfs: .../mksquashfs ...
#
# RUN THIS ON THE HEAD. It has its own public address and is not behind
# the compute NAT, so it can still pull when the nodes cannot. Idempotent:
# images already present are skipped, so re-running after adding a
# reference costs only the new one.
set -u
CACHE=/home/wohlgemuth/woodpecker/apptainer-cache
export APPTAINER_CACHEDIR="$CACHE"
export APPTAINER_TMPDIR="${APPTAINER_TMPDIR:-/home/wohlgemuth/woodpecker/apptainer-tmp-$$}"
mkdir -p "$CACHE/sif" "$APPTAINER_TMPDIR"
trap 'rm -rf "$APPTAINER_TMPDIR"' EXIT

# Taken from every docker:// reference in go-modules, rather than
# discovered one red build at a time. The fixtures naming
# example.invalid, registry.example and x/y:z are deliberately
# unresolvable and are not listed.
#
# lscr.io has no Docker Hub rate limit, but is pre-warmed anyway: the
# expensive part on a compute node is the SIF conversion, not the fetch.
#
# MinIO comes from QUAY, not Docker Hub. MinIO restricted its Docker Hub
# images, and the tag go-utils/tests3 pins is refused there outright:
#
#   reading manifest RELEASE.2025-09-07T16-13-09Z in docker.io/minio/minio:
#   requested access to the resource is denied
#
# quay.io serves that identical tag (verified, 200). CI points
# TESTS3_IMAGE_REF at it, so no source change is needed -- but the
# default in tests3.go is now unpullable for anyone without this.
REFS="
docker://docker.io/library/postgres:16-alpine
docker://docker.io/library/postgres:17-alpine
docker://docker.io/library/nats:2.11-alpine
docker://docker.io/pgvector/pgvector:pg17
docker://quay.io/minio/minio:RELEASE.2025-09-07T16-13-09Z
docker://docker.io/softwaremill/elasticmq-native:1.7.1
docker://lscr.io/linuxserver/openssh-server:latest
docker://docker.io/library/rust:1.91-bookworm
"

rc=0
for ref in $REFS; do
    [ -n "$ref" ] || continue
    name=$(echo "$ref" | sed 's|.*/||; s|:|-|g')
    out="$CACHE/sif/$name.sif"
    if [ -s "$out" ]; then
        echo "HAVE    $ref"
        continue
    fi
    echo "PULLING $ref"
    if apptainer pull --force "$out" "$ref" >"$APPTAINER_TMPDIR/pull.log" 2>&1; then
        echo "OK      $ref -> $(du -h "$out" | cut -f1)"
    else
        echo "FAILED  $ref"
        tail -3 "$APPTAINER_TMPDIR/pull.log" | sed 's/^/          /'
        rc=1
    fi
done
echo "--- cache ---"
du -sh "$CACHE" 2>/dev/null
exit $rc
