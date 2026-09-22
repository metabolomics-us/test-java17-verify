#!/bin/bash
# Pre-warm the SHARED Git LFS object cache that CI reads.
#
# wcmc keeps its test fixtures in LFS, and .gitattributes tracks *.csv,
# *.tsv, *.xlsx, *.ods and every mass-spec format. Measured, that is
# 3.48 GB across 199 files:
#
#   .csv  2053 MB   .tsv 892 MB   .xlsx 348 MB   .ods 132 MB
#   mass-spec formats + text fixtures together   51 MB
#
# Fetching it per build is untenable and fetching only the small subset
# means a suite that touches a bulk file aborts on a pointer, reported as
# "Unable to load a Suite class" with no mention of LFS.
#
# Git LFS objects are content-addressed by OID, so one store can back any
# number of checkouts safely: CI sets lfs.storage at this path, its
# `git lfs pull` finds every object already present, and nothing is
# downloaded. The cost is paid once, here.
#
# RUN THIS ON THE HEAD. It has the network path and writes to beegfs,
# which the compute nodes share. Idempotent: LFS skips objects it already
# has, so re-running after new fixtures land costs only the new ones.
set -u
STORE=/home/wohlgemuth/woodpecker/lfs-cache
WORK=/home/wohlgemuth/woodpecker/lfs-prewarm
REPO="${1:-https://github.com/metabolomics-us/wcmc.git}"
REF="${2:-master_ai}"

# RUN THIS INSIDE THE CI IMAGE. The head node has no git-lfs, and git's
# error for an unknown subcommand is
#
#   git: 'lfs' is not a git command.  The most similar command is refs
#
# which reads like a bad flag and cost two silent no-op runs before it was
# spotted -- the script "succeeded" both times because its exit code came
# through a pipe. Hence the guard, and hence the check that the store
# actually grew.
if ! git lfs version >/dev/null 2>&1; then
    echo "git-lfs is not available here. Run this inside the CI image:" >&2
    echo "  apptainer exec --bind /home/wohlgemuth/woodpecker \\" >&2
    echo "    /home/wohlgemuth/woodpecker/images/ci.sif $0" >&2
    exit 2
fi

mkdir -p "$STORE"
rm -rf "$WORK"; mkdir -p "$WORK"; cd "$WORK" || exit 1

git init -q -b "$REF" .
git config lfs.storage "$STORE"
git remote add origin "$REPO"

# Skip the smudge filter on fetch: checking 3.5 GB of working-tree files
# out is pure waste when the point is to populate the object store.
GIT_LFS_SKIP_SMUDGE=1 git fetch -q --no-tags --depth=1 origin "$REF" || { echo "fetch failed"; exit 1; }
GIT_LFS_SKIP_SMUDGE=1 git checkout -q FETCH_HEAD || { echo "checkout failed"; exit 1; }

# A bare `git lfs fetch` pulls every object referenced by the CHECKED-OUT
# commit, which is the set CI needs and all a depth-1 clone can see.
echo "fetching every LFS object into $STORE"
git lfs fetch 2>&1 | tail -3
rc=$?

echo "--- store ---"
du -sh "$STORE" 2>/dev/null
find "$STORE" -type f 2>/dev/null | wc -l | sed 's/^/objects: /'
objects=$(find "$STORE" -type f 2>/dev/null | wc -l)
cd /; rm -rf "$WORK"
if [ "$objects" -eq 0 ]; then
    echo "store is still empty -- nothing was fetched" >&2
    exit 1
fi
exit $rc
