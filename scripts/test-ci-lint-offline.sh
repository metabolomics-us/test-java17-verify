#!/usr/bin/env bash
# test-ci-lint-offline.sh -- the lint gate must not need Galaxy.
#
# Why this exists: left online, ansible-lint runs its OWN
#   ansible-galaxy collection install -v -r requirements.yml -p <ansible-compat cache>
# on EVERY run (and refreshes its JSON schemas). Two failures follow. A Galaxy
# 502 fails the gate with no violation named at all -- pipeline 63, 2026-11-08,
# where every other gate step on the same diff was green and a bare rerun was
# green too. And that download lands in lint's private cache rather than the
# ANSIBLE_COLLECTIONS_PATH the gate installed into, so ansible warns "not part
# of the configured Ansible collections paths" about the copy that then wins
# resolution (issue #221).
#
# The fix is --offline plus a pinned collections path. This harness pins the fix
# from both sides: offline lint still resolves collection modules from the
# installed path, and offline lint demonstrably does not fetch them.
#
# No network is needed by the assertions themselves; the positive case needs the
# collections to be installed, which ops/ci/woodpecker-gates.sh guarantees.
set -uo pipefail
root=$(cd "$(dirname "$0")/.." && pwd); cd "$root" || exit 1
ok=0; bad=0
good(){ ok=$((ok+1));   printf '  ok: %s\n' "$*"; }
bad(){  bad=$((bad+1)); printf '  FAIL: %s\n' "$*"; }

need(){   # need <tool>
  command -v "$1" >/dev/null 2>&1 && return 0
  if [ "${STRICT_TOOLS:-0}" = "1" ]; then bad "$1 not installed (STRICT_TOOLS=1)"; return 1; fi
  printf '  skip: %s not installed\n' "$1"; skip=1; return 1
}
skip=0

for t in ansible-lint ansible-galaxy; do need "$t" || true; done
if [ "$skip" = 1 ]; then
  if [ "$bad" -eq 0 ]; then printf '\nSKIP: tooling absent (%d pinned)\n' "$ok"; exit 0
  else printf '\nFAILURES (%d)\n' "$bad"; exit 1; fi
fi

tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT

# A playbook that uses ansible.posix, the collection the head playbooks need
# (authorized_key, selinux). Module resolution happens at parse time, so this
# exercises exactly what the gate exercises, without touching a host.
#
# It sits in a scratch directory that becomes ansible-lint's project dir: lint
# filters lintables to files under its project dir, so a path outside the
# checkout is silently reported as "0 files" -- which would make every assertion
# below vacuously true. The repo's own config is passed with -c so profile and
# skip-list match what the gate runs.
mkdir -p "$tmp/probe"
cat > "$tmp/probe/play.yml" <<'YAML'
---
- name: Probe collection module resolution
  hosts: localhost
  gather_facts: false
  tasks:
    - name: Use a collection module
      ansible.posix.authorized_key:
        user: nobody
        key: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIpinfixture fixture"
        state: absent
      when: false
YAML
run_probe() {   # run_probe <HOME> <XDG_CACHE_HOME> <ANSIBLE_COLLECTIONS_PATH>
  ( cd "$tmp" || exit 1
    unset ANSIBLE_CONFIG     # the repo's ansible.cfg carries a vault password file; this probe needs neither
    HOME="$1" XDG_CACHE_HOME="$2" ANSIBLE_COLLECTIONS_PATH="$3" \
      ansible-lint --offline -c "$root/ansible/.ansible-lint" probe/play.yml 2>&1 )
}

# Where the gate puts collections, and where lint would put a downloaded copy.
colls="${ANSIBLE_COLLECTIONS_PATH:-$HOME/.ansible/collections}"
have_posix=0
[ -d "$colls/ansible_collections/ansible/posix" ] && have_posix=1

# ---- 1. offline lint resolves collection modules from the installed path ----
if [ "$have_posix" = 1 ]; then
  cache=$(mktemp -d)
  out=$(run_probe "$tmp/home" "$cache" "$colls"); rc=$?
  [ "$rc" -eq 0 ] && good "--offline lint resolves ansible.posix from ANSIBLE_COLLECTIONS_PATH" \
                  || bad "--offline lint failed (rc $rc) with collections installed: $(printf '%s' "$out" | tail -2)"
  # Strong form of "did not download": lint's own cache is empty of collections.
  if [ -z "$(find "$cache/ansible-compat" -type d -name ansible_collections 2>/dev/null)" ]; then
    good "no collection copy appeared in the lint cache"
  else
    bad "lint populated its own cache: that copy shadows the installed one"
  fi
  rm -rf "$cache"
elif [ "${STRICT_TOOLS:-0}" = "1" ]; then
  bad "ansible.posix absent from $colls: the gate installs collections before test-all.sh, so a CI run without them means the gate's own install (or its presence assert) is broken"
else
  printf '  skip: ansible.posix not installed here (run: ansible-galaxy collection install -r ansible/requirements.yml)\n'
fi

# ---- 2. --offline really does not fetch ----
# Point collections at an empty dir with an empty HOME and an empty cache: if
# offline mode could fetch, it would fetch and this would pass. It must instead
# name the unresolved module. This is the failure signature scripts/test-all.sh
# uses to decide whether to retry online.
mkdir -p "$tmp/empty"
cache=$(mktemp -d)
out=$(run_probe "$tmp/empty" "$cache" "$tmp/empty"); rc=$?
[ "$rc" -ne 0 ] && bad_rc_ok=1 || bad_rc_ok=0
[ "$bad_rc_ok" = 1 ] && good "--offline fails rather than reaching the network (rc $rc)" \
                      || bad "--offline passed with no collections installed: it fetched, which is the bug"
case "$out" in
  *"couldn't resolve module/action"*) good "failure names the unresolved module (the retry signature)" ;;
  *) bad "failure does not look like an unresolved module: $(printf '%s' "$out" | tail -3)" ;;
esac
if [ -z "$(find "$cache/ansible-compat" -type d -name ansible_collections 2>/dev/null)" ]; then
  good "nothing was downloaded into the lint cache"
else
  bad "--offline downloaded collections into $cache/ansible-compat"
fi
rm -rf "$cache"

# ---- 3. the two scripts still say what the behaviour above depends on ----
grep -q "ansible-lint --offline" scripts/test-all.sh \
  && good "scripts/test-all.sh lints --offline" \
  || bad "scripts/test-all.sh no longer lints --offline"
grep -q "couldn't resolve module/action" scripts/test-all.sh \
  && good "scripts/test-all.sh distinguishes missing collections from lint violations" \
  || bad "scripts/test-all.sh lost the retry signature; it would now report missing collections as lint failures"
grep -q "export ANSIBLE_COLLECTIONS_PATH" ops/ci/woodpecker-gates.sh \
  && good "the gate pins one collections directory" \
  || bad "the gate no longer pins ANSIBLE_COLLECTIONS_PATH"

printf '\n%d ok, %d fail\n' "$ok" "$bad"
[ "$bad" -eq 0 ] || exit 1
