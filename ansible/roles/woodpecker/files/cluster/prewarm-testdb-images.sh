#!/bin/bash
# Pre-warm the SHARED Apptainer cache used by CI test fixtures.
#
# go-modules' testdb harness starts its own Postgres per test package by
# pulling an image from Docker Hub. Six CI shards run on six nodes, each
# with its own node-local cache, so they all pull cold at once -- and the
# cluster egresses from ONE public IP, so Docker Hub's anonymous limit is
# shared by every node:
#
#   FATAL: TOOMANYREQUESTS: You have reached your unauthenticated pull
#   rate limit.
#
# Pulling once into a cache on the shared filesystem removes CI from the
# rate limit entirely: the images are already there, so no build pulls.
# Run this by hand when an image reference changes; it is idempotent.
set -u
CACHE=/home/wohlgemuth/woodpecker/apptainer-cache
export APPTAINER_CACHEDIR="$CACHE"
export APPTAINER_TMPDIR=${APPTAINER_TMPDIR:-/home/wohlgemuth/woodpecker/apptainer-tmp-$$}
mkdir -p "$CACHE" "$APPTAINER_TMPDIR"
trap 'rm -rf "$APPTAINER_TMPDIR"' EXIT

rc=0
for ref in \
    docker://docker.io/library/postgres:16-alpine \
    docker://docker.io/library/postgres:17-alpine \
    docker://docker.io/pgvector/pgvector:pg17 \
    docker://docker.io/library/rust:1.91-bookworm
do
    name=$(echo "$ref" | sed 's|.*/||; s|:|-|')
    out="$CACHE/sif/$name.sif"
    mkdir -p "$CACHE/sif"
    if [ -s "$out" ]; then
        echo "HAVE    $ref"
        continue
    fi
    echo "PULLING $ref"
    if apptainer pull --force "$out" "$ref" >/tmp/prewarm-$$.log 2>&1; then
        echo "OK      $ref -> $(du -h "$out" | cut -f1)"
    else
        echo "FAILED  $ref"
        tail -3 /tmp/prewarm-$$.log | sed 's/^/          /'
        rc=1
    fi
    rm -f /tmp/prewarm-$$.log
done
echo "--- cache ---"; du -sh "$CACHE" 2>/dev/null
exit $rc
