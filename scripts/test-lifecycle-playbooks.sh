#!/usr/bin/env bash
# test-lifecycle-playbooks.sh — syntax + guard behavior for the lifecycle/repair playbooks.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)/ansible"
fail=0
syn(){ ( cd "$ROOT" && ansible-playbook "playbooks/$1" --syntax-check >/dev/null 2>&1 ) \
  && echo "  ok: $1 syntax" || { echo "  FAIL: $1 syntax"; fail=1; }; }
hasrun(){ if grep -qiE -- "$2" "$ROOT/playbooks/$1"; then echo "  ok: $1 $3"; else echo "  FAIL: $1 $3"; fail=1; fi; }
hasnot(){ if grep -qiE -- "$2" "$ROOT/playbooks/$1"; then echo "  FAIL: $1 $3"; fail=1; else echo "  ok: $1 $3"; fi; }

# guard: refuses without confirm, passes with it (run against localhost, offline)
if ( cd "$ROOT" && ansible-playbook playbooks/_test-guard.yml -e node=kvm-node-7 >/dev/null 2>&1 ); then
  echo "  FAIL: guard passed without confirm=yes"; fail=1
else echo "  ok: guard refuses without confirm=yes"; fi
if ( cd "$ROOT" && ansible-playbook playbooks/_test-guard.yml -e node=kvm-node-7 -e confirm=yes >/dev/null 2>&1 ); then
  echo "  ok: guard passes with confirm=yes"
else echo "  FAIL: guard rejected confirm=yes"; fail=1; fi
# guard rejects a malformed node name
if ( cd "$ROOT" && ansible-playbook playbooks/_test-guard.yml -e node=bogus -e confirm=yes >/dev/null 2>&1 ); then
  echo "  FAIL: guard accepted malformed node"; fail=1
else echo "  ok: guard rejects malformed node name"; fi
# guard accepts a registered [storage] hostname that doesn't match the kvm-node-N pattern
if ( cd "$ROOT" && ansible-playbook playbooks/_test-guard.yml -e node=eclipse -e confirm=yes >/dev/null 2>&1 ); then
  echo "  ok: guard passes for registered non-kvm-node storage hostname (eclipse)"
else echo "  FAIL: guard rejected registered storage hostname eclipse"; fail=1; fi

syn reprovision.yml
hasrun reprovision.yml '_confirm\.yml'      "imports confirm guard"
hasrun reprovision.yml 'reprovision-node\.sh' "wraps reprovision-node.sh"
hasrun reprovision.yml 'workstation'        "documents run-from-workstation"
syn add-compute.yml
syn remove-compute.yml
syn health-check.yml
hasrun add-compute.yml 'tags=register|--tags register' "runs register phase"
hasrun add-compute.yml 'workstation'                    "documents run-from-workstation"
hasrun add-compute.yml 'proposed_provisioning' "MAC assertion is field-aware (csv DictReader)"
hasrun remove-compute.yml 'scontrol .*drain|scontrol update.*state=drain' "drains before removal"
hasrun remove-compute.yml 'wwctl node delete'           "deregisters from warewulf"

# resolve the real Spack Slurm client path (not a bare command name that
# resolves via PATH to the stale, never-updated slurm-ohpc RPM binaries)
for pb in add-compute.yml remove-compute.yml health-check.yml; do
  hasrun "$pb" '_resolve-slurm-client\.yml' "imports the Slurm client resolver"
  hasrun "$pb" 'slurm_spack_prefix' "uses the resolved Slurm client prefix"
  hasnot "$pb" '(command|shell): "?(sinfo|scontrol|squeue) ' "has no bare (PATH-resolved) sinfo/scontrol/squeue call"
done
hasrun _resolve-slurm-client.yml 'spack location -i slurm@' "looks up the head-native Spack Slurm prefix"
hasrun _resolve-slurm-client.yml 'target=\$\(spack arch --target\)' "disambiguates from the separate compute-targeted build"
syn add-storage.yml
syn remove-storage.yml
hasrun add-storage.yml 'tags=storage|--tags storage' "runs storage phase"
hasrun add-storage.yml 'addmirrorbuddygroup'         "pairs into a buddy group"
hasrun remove-storage.yml 'buddy|redundanc'          "guards buddy-group redundancy"
hasrun remove-storage.yml "groups..storage"           "redundancy guard counts the storage inventory group (not raw grep)"

syn drift-check.yml
hasrun drift-check.yml '--check' "uses ansible check mode"
hasrun drift-check.yml 'report|drift' "is report-only"
# must NOT contain any state-changing scontrol/wwctl build mutation
if grep -qE 'state=resume|state=drain|node delete|overlay build|power (on|cycle)' "$ROOT/playbooks/drift-check.yml"; then
  echo "  FAIL: drift-check.yml contains a mutating action"; fail=1
else echo "  ok: drift-check.yml has no mutating actions"; fi

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
