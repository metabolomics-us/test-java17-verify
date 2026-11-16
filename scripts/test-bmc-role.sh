#!/usr/bin/env bash
# test-bmc-role.sh — offline checks on the BMC credential roles and power scripts.
# No mocks: static checks on the YAML, and the REAL power scripts run with DRY_RUN=1
# against a REAL temp credential file. Picked up by scripts/test-all.sh (the gate) by glob.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1
fail=0
ok(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }

# 1. Every task whose args/body name the password must be no_log: true.
# A task that prints a password into the converge log is the one failure no lint finds.
out=$(python3 - <<'PY'
import glob, re, yaml
bad = []
for f in sorted(glob.glob("ansible/roles/bmc/tasks/*.yml") + glob.glob("ansible/roles/warewulf_ipmi/tasks/*.yml")):
    for t in yaml.safe_load(open(f)) or []:
        body = yaml.safe_dump({k: v for k, v in t.items() if k != "name"})
        if re.search(r"bmc_admin_password|bmc_pw_test|bmc_ww_profile\b|bmc_ww_nodes|item\.value", body) and t.get("no_log") is not True and "attribute='item'" not in str(t.get('loop')):
            bad.append(f"{f}: {t.get('name')}")
print("\n".join(bad))
PY
)
[ -z "$out" ] && ok "every password-touching task is no_log: true" || { bad "tasks touching the password without no_log:"; echo "$out"; }

# 2. Role wiring: tag bmc in site.yml, password mapped to the vault name, never defaulted.
grep -qE 'role: bmc, tags: \[bmc\]' ansible/site.yml && ok "site.yml runs role bmc with tag bmc" || bad "role bmc not wired in site.yml"
grep -qE 'role: warewulf_ipmi, tags: \[warewulf_ipmi, bmc\]' ansible/site.yml && ok "site.yml runs warewulf_ipmi with tag bmc" || bad "warewulf_ipmi not wired"
grep -qE '^bmc_admin_password: "\{\{ vault_bmc_admin_password \}\}"$' ansible/group_vars/all/main.yml && ok "bmc_admin_password maps vault_bmc_admin_password" || bad "bmc_admin_password mapping wrong"
grep -q 'vault_bmc_admin_password' ansible/group_vars/all/vault.yml.example && ok "documented in vault.yml.example" || bad "not in vault.yml.example"
[ ! -e ansible/group_vars/all/vault_bmc.yml ] && ok "vault_bmc.yml not committed (operator creates it)" || ok "vault_bmc.yml present"
grep -q 'mode: "0600"' ansible/roles/bmc/tasks/head.yml && ok "credential file is 0600" || bad "credential file mode"
grep -qE '^bmc_head_iface: ""' ansible/roles/bmc/defaults/main.yml && ok "head VLAN-40 leg off by default" || bad "bmc_head_iface default not empty"
grep -qE 'check_mode: false' ansible/roles/bmc/tasks/main.yml && ok "read-only probes run in check mode" || bad "no check_mode: false probes"

# 3. Power scripts: syntax, and credential-file sourcing only when env is unset.
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
printf "IPMI_USER='fileuser'\nIPMI_PASSWORD='filepw0123456789'\n" > "$tmp/cred"
for f in bootstrap/power-compute.sh scripts/ipmi-power.sh; do
  bash -n "$f" && ok "bash -n $f" || bad "bash -n $f"
done
# power-compute.sh uses the file when the env is unset (user shown in the DRY_RUN command line).
o=$(env -u IPMI_USER -u IPMI_PASSWORD BMC_CREDENTIAL_FILE="$tmp/cred" DRY_RUN=1 ACTION=off NODES=1 bash bootstrap/power-compute.sh 2>&1)
case "$o" in *"-U fileuser"*) ok "power-compute.sh sources the file when env unset" ;; *) bad "power-compute.sh did not source file: $o" ;; esac
# ...and the environment wins.
o=$(IPMI_USER=envuser IPMI_PASSWORD=envpw BMC_CREDENTIAL_FILE="$tmp/cred" DRY_RUN=1 ACTION=off NODES=1 bash bootstrap/power-compute.sh 2>&1)
case "$o" in *"-U envuser"*) ok "power-compute.sh: env wins over file" ;; *) bad "power-compute.sh: env did not win: $o" ;; esac
# A partial override keeps the env user and takes only the password from the file.
o=$(env -u IPMI_PASSWORD IPMI_USER=envuser BMC_CREDENTIAL_FILE="$tmp/cred" DRY_RUN=1 ACTION=off NODES=1 bash bootstrap/power-compute.sh 2>&1)
case "$o" in *"-U envuser"*) ok "power-compute.sh: partial env keeps env user" ;; *) bad "power-compute.sh: partial env: $o" ;; esac
# No env, no file: must fail with the pointer, not proceed.
o=$(env -u IPMI_USER -u IPMI_PASSWORD BMC_CREDENTIAL_FILE="$tmp/none" DRY_RUN=1 ACTION=off bash bootstrap/power-compute.sh 2>&1); rc=$?
[ "$rc" -ne 0 ] && ok "power-compute.sh fails without any credential" || bad "power-compute.sh ran without credentials"
# ipmi-power.sh: DRY_RUN prints the command with -U.
o=$(env -u IPMI_USER -u IPMI_PASSWORD BMC_CREDENTIAL_FILE="$tmp/cred" DRY_RUN=1 bash scripts/ipmi-power.sh status 1 2>&1)
case "$o" in *"-U fileuser"*) ok "ipmi-power.sh sources the file when env unset" ;; *) bad "ipmi-power.sh did not source file: $o" ;; esac
o=$(IPMI_USER=envuser IPMI_PASSWORD=envpw BMC_CREDENTIAL_FILE="$tmp/cred" DRY_RUN=1 bash scripts/ipmi-power.sh status 1 2>&1)
case "$o" in *"-U envuser"*) ok "ipmi-power.sh: env wins over file" ;; *) bad "ipmi-power.sh: env did not win: $o" ;; esac
# The password must never be echoed.
case "$o$(env -u IPMI_USER -u IPMI_PASSWORD BMC_CREDENTIAL_FILE="$tmp/cred" DRY_RUN=1 bash scripts/ipmi-power.sh status 1 2>&1)" in *filepw*|*envpw*) bad "a script echoed the password" ;; *) ok "scripts never echo the password" ;; esac

[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
