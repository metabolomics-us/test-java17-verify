#!/usr/bin/env bash
#
# test-compute-image-python.sh — pins a Python new enough for the workload.
#
# The metabolomics requirements.txt pins numpy>=2.1.1, which publishes no build
# for Python 3.9. Rocky 9 ships 3.9 as /usr/bin/python3, so the aggregator's
# venv build fails with "No matching distribution found for numpy>=2.1.1" and
# the JVM then dies in Spring startup on a missing 'lcbextension' — three
# layers away from the real cause.
#
# The Scala side runs a bare `python3 -m venv` (ResourceUtils.scala) with no
# property to point it at another interpreter, so the image has to supply a
# default python3 that satisfies the requirements. hive gets this free from
# Ubuntu's 3.10; Rocky 9 needs the symlink repointed.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/scripts/ww-build-image.sh"

fail=0
[ -f "$BUILD" ] || { echo "FAIL: $BUILD missing"; exit 1; }

# The interpreter must be installed into the rootfs. Anchor on the executed dnf
# line and follow only its backslash continuations, so a mention in a comment
# cannot satisfy this.
pkg_list="$(awk '
  /^run dnf --installroot/ { inlist = 1 }
  inlist { print; if ($0 !~ /\\$/) exit }
' "$BUILD")"

if printf '%s\n' "$pkg_list" | grep -qE '(^|[[:space:]])python3\.1[1-9]([[:space:]]|$)'; then
  echo "  ok: a python3.11+ interpreter is installed into the image"
else
  echo "  FAIL: no python3.11+ in the dnf --installroot package list of $BUILD"
  fail=1
fi

# Installing it is not enough: `python3` itself must resolve to it, because that
# is the name ResourceUtils invokes.
if grep -qE '^run ln -sf /usr/bin/python3\.1[1-9] .*/usr/bin/python3"?$' "$BUILD"; then
  echo "  ok: /usr/bin/python3 is repointed at the newer interpreter"
else
  echo "  FAIL: /usr/bin/python3 is not repointed in $BUILD"
  fail=1
fi

if grep -q "numpy>=2.1.1" "$BUILD"; then
  echo "  ok: the build script records why the newer Python is required"
else
  echo "  FAIL: the rationale comment is missing from $BUILD"
  fail=1
fi

if [ "$fail" -eq 0 ]; then echo "test-compute-image-python.sh: PASS"; else echo "test-compute-image-python.sh: FAIL"; fi
exit "$fail"
