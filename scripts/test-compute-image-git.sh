#!/usr/bin/env bash
#
# test-compute-image-git.sh — pins git into the compute node image.
#
# git is a RUN-time dependency of the metabolomics workload, not a build-time
# convenience. The aggregator builds a Python venv on the compute node and
# pip-installs masscube directly from its GitHub URL, so pip shells out to git.
# On a node without it, the failure surfaces four layers up as a Spring
# UnsatisfiedDependencyException on bean 'costFocussedLoader' whose real cause
# is "Cannot find command 'git'" — which reads like an application bug and cost
# a full afternoon to trace back to the image.
#
# hive's compute nodes carry /usr/bin/git. whiteale's did not, and the nodes are
# stateless Warewulf images, so installing it on a running node is lost at the
# next boot: it has to be in the image build or it is not really there.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/scripts/ww-build-image.sh"

fail=0

[ -f "$BUILD" ] || { echo "FAIL: $BUILD missing"; exit 1; }

# The package must sit in the dnf --installroot invocation that populates the
# rootfs, not merely appear somewhere in the file. Anchor on the executed
# command line and follow only its backslash continuations: an earlier draft
# ranged from any mention of "dnf --installroot" to the next blank line, which
# swept in the comment block above and passed while git was absent from the
# list -- a test that could not fail.
pkg_list="$(awk '
  /^run dnf --installroot/ { inlist = 1 }
  inlist { print; if ($0 !~ /\\$/) exit }
' "$BUILD")"

if printf '%s\n' "$pkg_list" | grep -qE '(^|[[:space:]])git([[:space:]]|$)'; then
  echo "  ok: git is installed into the compute image rootfs"
else
  echo "  FAIL: git is not in the dnf --installroot package list of $BUILD"
  fail=1
fi

# Guard the reason, so a future trim of the list does not quietly drop it.
if grep -q "pip-installs masscube" "$BUILD"; then
  echo "  ok: the build script records why git is required"
else
  echo "  FAIL: the rationale comment for git is missing from $BUILD"
  fail=1
fi

if [ "$fail" -eq 0 ]; then echo "test-compute-image-git.sh: PASS"; else echo "test-compute-image-git.sh: FAIL"; fi
exit "$fail"
