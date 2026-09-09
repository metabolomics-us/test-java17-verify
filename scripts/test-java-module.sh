#!/usr/bin/env bash
#
# test-java-module.sh — pins the shared JDK install.
#
# This cluster shipped with no JDK: the local OpenHPC stack has no java, there is no
# /usr/lib/jvm, and CVMFS's spack JDKs are built against glibc 2.35 while this is
# Rocky 9 at 2.34 (see zz-cvmfs-modules.sh). Every JAR job therefore failed with no
# java on PATH.
#
# Two properties matter and are easy to break:
#   - the install must live under /opt/ohpc/pub, which is BeeGFS-shared. Anywhere
#     node-local reaches the head only, and the compute nodes are stateless Warewulf
#     images, so the next reboot loses it.
#   - both `jdk` and `openjdk` must resolve. The deployed job scripts disagree:
#     go-run-compute-node does `module load jdk`, the service scripts `module load
#     openjdk`. Providing one silently leaves half the fleet without java.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TASKS="$ROOT/ansible/roles/head/tasks/java.yml"
MAIN="$ROOT/ansible/roles/head/tasks/main.yml"

fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"
  else echo "  FAIL: $1 — pattern '$2' not found in $3"; fail=1; fi; }

[ -f "$TASKS" ] || { echo "FAIL: $TASKS missing"; exit 1; }

check "java.yml is imported by the head role" 'import_tasks: java\.yml' "$MAIN"
check "installs under the shared /opt/ohpc/pub tree" '/opt/ohpc/pub/apps/openjdk' "$TASKS"
check "download goes through get_url"               'ansible.builtin.get_url' "$TASKS"
check "download is checksum-verified"              'checksum: "sha256:' "$TASKS"

# unarchive has no checksum parameter and errors if handed one, so the verification
# must sit on the get_url task. Guard the shape, not just the presence of a string.
if awk '/ansible.builtin.unarchive:/{u=1} u&&/checksum:/{print "hit"; exit}' "$TASKS" | grep -q hit; then
  echo "  FAIL: checksum passed to unarchive; that parameter belongs to get_url"
  fail=1
else
  echo "  ok: checksum is not passed to unarchive"
fi
check "install is idempotent via creates"          'creates: "\{\{ java_home \}\}/bin/java"' "$TASKS"
check "exports JAVA_HOME"                          'setenv JAVA_HOME' "$TASKS"
check "puts the jdk on PATH"                       'prepend-path PATH' "$TASKS"
check "creates both module names"                  'loop: \[openjdk, jdk\]' "$TASKS"
check "modulefiles are TCL-tagged for Lmod"        '#%Module1\.0' "$TASKS"
check "is a Java 21 build"                         'openjdk/21|OpenJDK21U|21\.0\.' "$TASKS"

# A node-local install would reach the head only; the compute nodes are stateless.
if grep -qE 'dest: /(usr|opt/java|usr/lib/jvm)' "$TASKS"; then
  echo "  FAIL: JDK installed outside the shared /opt/ohpc/pub tree"
  fail=1
else
  echo "  ok: nothing installed to a node-local path"
fi

[ "$fail" -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
