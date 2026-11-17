#!/usr/bin/env bash
# test-mikrotik-opt-in.sh — the MikroTik inventory is opt-in, and being opted out must
# never fail a convergence.
#
# Why this exists: #244 made the collector provisioning conditional on the monitor
# credential existing. The credential does exist — vault_mikrotik_monitor_password is an
# encrypted value committed in group_vars/all/main.yml — while mikrotik_inventory_known_hosts
# has no value at all. So the assert that is supposed to protect the collector ran on
# every `--tags monitoring` convergence of the head and aborted the play, taking the
# certificate probe, Grafana and Prometheus work with it. Observed 2026-11-16: the head
# could only be converged with `--skip-tags mikrotik_inventory`.
#
# The decision under test is Ansible's, not this script's: the fixture play imports
# roles/monitoring/tasks/mikrotik_inventory.yml unmodified, in check mode, over a copy of
# the inventory with no group_vars beside it (so the real vault is never loaded and the
# credential is whatever -e says it is). A negative case only counts when the assert's own
# fail_msg is in the output — a bare nonzero exit is also what a syntax or vault error
# looks like, and would make the case pass vacuously.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)/ansible"
fail=0

GINV="$(mktemp -d)"; trap 'rm -rf "$GINV"' EXIT
cp "$ROOT/inventory/hosts.ini" "$GINV/hosts.ini"

run() { ansible-playbook -i "$GINV/hosts.ini" playbooks/_test-mikrotik-gate.yml \
          --check --tags mikrotik_inventory --limit kvm-node-12 "$@" 2>&1; }  # creds per case

converges() { # $1 label, rest = -e vars
  local label=$1 out; shift
  if out="$(cd "$ROOT" && run "$@")"; then
    echo "  ok: converges — $label"
  else
    echo "  FAIL: convergence failed — $label"; tail -6 <<<"$out" | sed 's/^/      /'; fail=1
  fi
}

refuses() { # $1 fail_msg fragment, $2 label, rest = -e vars
  local want=$1 label=$2 out; shift 2
  out="$(cd "$ROOT" && run "$@")" && { echo "  FAIL: gate passed, expected refusal — $label"; fail=1; return; }
  if grep -qF -- "$want" <<<"$out"; then
    echo "  ok: refuses — $label ($want)"
  else
    echo "  FAIL: failed for another reason — $label:"; tail -6 <<<"$out" | sed 's/^/      /'; fail=1
  fi
}

# Nothing configured at all: still converges, and says what is missing.
converges 'no credential, not enabled' -e vault_mikrotik_monitor_password=
# The production state: credential present, host keys never pinned, feature not enabled.
converges 'credential present, no pinned host keys, not enabled' \
  -e vault_mikrotik_monitor_password=notarealsecret -e mikrotik_inventory_known_hosts=
# Opting in without pinned host keys must still be refused: an unpinned collector would
# hand a read-only credential to whatever answers that address.
refuses 'Provide verified OpenSSH known_hosts entries' \
  'enabled without pinned host keys' \
  -e vault_mikrotik_monitor_password=notarealsecret \
  -e mikrotik_inventory_known_hosts= -e mikrotik_inventory_enabled=true

# The textfile writer contract is not part of the opt-in: other collectors depend on the
# directory being group-writable, setgid and sticky whether or not this one is enabled.
if grep -qE 'mikrotik_inventory_enabled' <(grep -A3 "Shared textfile directory" \
      "$ROOT/roles/monitoring/tasks/mikrotik_inventory.yml"); then
  echo "  FAIL: the textfile directory contract is gated behind the MikroTik opt-in"; fail=1
else
  echo "  ok: textfile contract stays ungated"
fi

# Defaults must declare the opt-in, so `--check` on any host shows the intended state.
if grep -qE '^mikrotik_inventory_enabled:[[:space:]]*false' "$ROOT/roles/monitoring/defaults/main.yml"; then
  echo "  ok: defaults declare mikrotik_inventory_enabled: false"
else
  echo "  FAIL: mikrotik_inventory_enabled is not declared false in role defaults"; fail=1
fi

[ "$fail" -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
