#!/usr/bin/env bash
# test-bootstrap.sh — offline (DRY_RUN + bash -n) checks for the Phase-0 scripts.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail=0
check(){ if grep -qE -- "$2" "$3"; then echo "  ok: $1"; else echo "  FAIL: $1"; fail=1; fi; }

for s in bootstrap/install-head.sh bootstrap/handoff.sh; do
  bash -n "$ROOT/$s" && echo "  ok: $s parses" || { echo "  FAIL: $s syntax"; fail=1; }
done

I="$ROOT/bootstrap/install-head.sh"
out="$(IPMI_USER=testuser IPMI_PASSWORD=testpass ISO=/tmp/rocky.iso DRY_RUN=1 bash "$I" 2>&1)" || true
echo "$out" | grep -qE 'ipmitool -I lanplus -H 192\.168\.40\.31' && echo "  ok: drives head BMC over IPMI lanplus" || { echo "  FAIL: no IPMI to 40.31"; fail=1; }
echo "$out" | grep -qiE 'redfish' && { echo "  FAIL: must not reference Redfish"; fail=1; } || echo "  ok: no Redfish reference"
echo "$out" | grep -qiE 'iKVM|virtual media' && echo "  ok: documents vmedia mechanism" || { echo "  FAIL: no vmedia mechanism"; fail=1; }
echo "$out" | grep -qE 'chassis (power|bootdev)' && echo "  ok: power/bootdev control" || { echo "  FAIL: no power/bootdev"; fail=1; }

H="$ROOT/bootstrap/handoff.sh"
check "handoff clones to /root/cluster" '/root/cluster'                 "$H"
check "handoff installs ansible-core"   'ansible-core'                  "$H"
check "handoff installs collections"    'ansible-galaxy .*requirements\.yml' "$H"
check "handoff records the delivered commit" '\.cluster-rev'            "$H"
check "handoff says which revision it stamps" 'Recording delivered revision' "$H"

# DRY_RUN must show the stamp it would write, without writing it: an rsync handoff leaves the tree
# with no revision of its own, and .cluster-rev is the only thing that can later say which commit the
# head is converging from.
hout="$(DRY_RUN=1 bash "$H" 2>&1)" || true
echo "$hout" | grep -q 'cat > .*/\.cluster-rev' \
  && echo "  ok: dry-run shows the provenance stamp" || { echo "  FAIL: dry-run writes no stamp"; fail=1; }
echo "$hout" | grep -qE '^commit=[0-9a-f]{7,}' \
  && echo "  ok: dry-run stamp carries a real commit" || { echo "  FAIL: dry-run stamp has no commit"; fail=1; }
echo "$hout" | grep -qE '^mode=rsync$' \
  && echo "  ok: dry-run stamp records the delivery mode" || { echo "  FAIL: stamp omits the mode"; fail=1; }

P="$ROOT/scripts/cluster-tree-provenance.sh"
bash -n "$P" && echo "  ok: cluster-tree-provenance.sh parses" || { echo "  FAIL: provenance script syntax"; fail=1; }

# A stamp-only tree (what an rsync handoff actually leaves on the head).
stamp_tree=$(mktemp -d)
printf 'commit=deadbeefcafe\nbranch=main\nmode=rsync\ndelivered=2026-11-01T00:00:00Z\nsource=workstation\n' \
  > "$stamp_tree/.cluster-rev"
pout=$(bash "$P" "$stamp_tree")
echo "$pout" | grep -q '^commit=deadbeefcafe$' \
  && echo "  ok: reads commit from .cluster-rev" || { echo "  FAIL: commit not read from stamp"; fail=1; }
echo "$pout" | grep -q '^origin=stamp$' \
  && echo "  ok: names the provenance source as the stamp" || { echo "  FAIL: origin not 'stamp'"; fail=1; }
echo "$pout" | grep -qE '^age_days=[0-9]+$' \
  && echo "  ok: turns the delivered timestamp into an age" || { echo "  FAIL: no age from stamp"; fail=1; }

# A tree with neither commits nor a stamp: the report must say so rather than print nothing, because
# a caller that reads an empty report would call an unknown baseline clean.
none_tree=$(mktemp -d)
nout=$(bash "$P" "$none_tree")
echo "$nout" | grep -q '^origin=none$' \
  && echo "  ok: reports origin=none for a tree with no history" || { echo "  FAIL: silent on unknown provenance"; fail=1; }
echo "$nout" | grep -q '^note=' \
  && echo "  ok: states why the baseline is unknown" || { echo "  FAIL: no note on unknown provenance"; fail=1; }

# A real git tree wins over the stamp, since history beats a note about history.
git_tree=$(mktemp -d)
git -C "$git_tree" -c init.defaultBranch=main init -q
echo hi > "$git_tree/x"; git -C "$git_tree" add x
git -C "$git_tree" -c user.email=t@example.invalid -c user.name=test commit -q -m one
want=$(git -C "$git_tree" rev-parse HEAD)
gout=$(bash "$P" "$git_tree")
echo "$gout" | grep -q "^commit=$want$" \
  && echo "  ok: reports the real HEAD over .cluster-rev" || { echo "  FAIL: git HEAD not preferred"; fail=1; }
echo "$gout" | grep -q '^origin=git$' \
  && echo "  ok: names the provenance source as git" || { echo "  FAIL: origin not 'git'"; fail=1; }

# The production shape after a handoff: an rsync delivery copies .git along, so the tree has history
# AND a stamp. History answers "which commit"; only the stamp answers "how did it arrive", so
# origin=git must not be reported as mode=git.
printf 'commit=deadbeefcafe\nbranch=main\nmode=rsync\ndelivered=2026-11-01T00:00:00Z\nsource=workstation\n' \
  > "$git_tree/.cluster-rev"
g2out=$(bash "$P" "$git_tree")
echo "$g2out" | grep -q "^commit=$want$" \
  && echo "  ok: git HEAD still wins over a stale stamp" || { echo "  FAIL: stale stamp beat git HEAD"; fail=1; }
echo "$g2out" | grep -q '^origin=git$' \
  && echo "  ok: origin stays git when both sources exist" || { echo "  FAIL: origin lost when stamped"; fail=1; }
echo "$g2out" | grep -q '^mode=rsync$' \
  && echo "  ok: mode read from the stamp, not inferred from origin" || { echo "  FAIL: mode inferred as git"; fail=1; }
echo "$g2out" | grep -q '^source=workstation$' \
  && echo "  ok: delivering host read from the stamp" || { echo "  FAIL: delivery source dropped"; fail=1; }
rm -rf "$stamp_tree" "$none_tree" "$git_tree"

( cd "$ROOT/ansible" && ansible-playbook playbooks/bootstrap-head.yml --syntax-check >/dev/null 2>&1 ) \
  && echo "  ok: bootstrap-head.yml syntax" || { echo "  FAIL: bootstrap-head.yml syntax"; fail=1; }
[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
