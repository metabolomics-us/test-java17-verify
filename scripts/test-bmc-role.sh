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
        if re.search(r"bmc_admin_password|bmc_compute_password|bmc_pw_test|bmc_ww_profile\b|bmc_ww_nodes|item\.value", body) and t.get("no_log") is not True:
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
[ "$(head -c 15 ansible/group_vars/all/vault_bmc.yml 2>/dev/null)" = '$ANSIBLE_VAULT;' ] && ok "vault_bmc.yml is ansible-vault encrypted" || bad "vault_bmc.yml missing or NOT encrypted (first line must start with \$ANSIBLE_VAULT;)"
grep -qE '^bmc_compute_password: "\{\{ vault_bmc_compute_password \}\}"$' ansible/group_vars/all/main.yml && ok "bmc_compute_password maps vault_bmc_compute_password" || bad "bmc_compute_password mapping wrong"
# The head/storage admin password must never go through Warewulf (served over unauthenticated HTTP).
if grep -vE '^\s*#|!= bmc_admin_password|differ from bmc_admin_password' ansible/roles/warewulf_ipmi/tasks/main.yml | grep -q bmc_admin_password; then bad "warewulf_ipmi uses bmc_admin_password"; else ok "warewulf_ipmi never uses bmc_admin_password"; fi
grep -qE '^bmc_warewulf_write: false' ansible/roles/warewulf_ipmi/defaults/main.yml && ok "profile-wide IPMI write is off by default (canary only)" || bad "bmc_warewulf_write default not false"
grep -q 'mode: "0600"' ansible/roles/bmc/tasks/head.yml && ok "credential file is 0600" || bad "credential file mode"
grep -qE '^bmc_head_iface: ""' ansible/roles/bmc/defaults/main.yml && ok "head VLAN-40 leg off by default" || bad "bmc_head_iface default not empty"
grep -qE 'check_mode: false' ansible/roles/bmc/tasks/main.yml && ok "read-only probes run in check mode" || bad "no check_mode: false probes"

# 3. Power scripts: syntax, and credential-file sourcing only when env is unset.
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
printf "IPMI_USER='fileuser'\nIPMI_PASSWORD='filepw0123456789'\nIPMI_ADMIN_PASSWORD='adminpw012345678'\n" > "$tmp/cred"
# A credential file that tries to run code must not: it is parsed, not sourced.
printf "IPMI_USER='fileuser'\nIPMI_PASSWORD='x'\ntouch %s/pwned\n" "$tmp" > "$tmp/evil"
env -u IPMI_USER -u IPMI_PASSWORD BMC_CREDENTIAL_FILE="$tmp/evil" DRY_RUN=1 ACTION=off NODES=1 bash bootstrap/power-compute.sh >/dev/null 2>&1
[ ! -e "$tmp/pwned" ] && ok "credential file is parsed, not executed" || bad "credential file was executed"
for f in bootstrap/power-compute.sh scripts/ipmi-power.sh; do
  bash -n "$f" && ok "bash -n $f" || bad "bash -n $f"
done
# power-compute.sh uses the file when the env is unset (user shown in the DRY_RUN command line).
o=$(env -u IPMI_USER -u IPMI_PASSWORD BMC_CREDENTIAL_FILE="$tmp/cred" DRY_RUN=1 ACTION=off NODES=1 bash bootstrap/power-compute.sh 2>&1)
case "$o" in *"-U fileuser"*) ok "power-compute.sh reads the file when env unset" ;; *) bad "power-compute.sh did not read file: $o" ;; esac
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
case "$o" in *"-U fileuser"*) ok "ipmi-power.sh reads the file when env unset" ;; *) bad "ipmi-power.sh did not read file: $o" ;; esac
o=$(IPMI_USER=envuser IPMI_PASSWORD=envpw BMC_CREDENTIAL_FILE="$tmp/cred" DRY_RUN=1 bash scripts/ipmi-power.sh status 1 2>&1)
case "$o" in *"-U envuser"*) ok "ipmi-power.sh: env wins over file" ;; *) bad "ipmi-power.sh: env did not win: $o" ;; esac
# The password must never be echoed.
case "$o$(env -u IPMI_USER -u IPMI_PASSWORD BMC_CREDENTIAL_FILE="$tmp/cred" DRY_RUN=1 bash scripts/ipmi-power.sh status 1 2>&1)" in *filepw*|*envpw*|*adminpw*) bad "a script echoed the password" ;; *) ok "scripts never echo the password" ;; esac

# In a YAML block scalar there is no YAML unescaping, so '\\s' reaches the regex
# as a literal backslash: measured on the head, it marked every node unregistered.
if grep -n "\\\\\\\\s'" ansible/roles/warewulf_ipmi/tasks/main.yml ansible/roles/bmc/tasks/*.yml; then
  bad "double-escaped \\s in a role regex"
else
  ok "no double-escaped \\s in the role regexes"
fi
[ $fail -eq 0 ] && echo "ALL PASS" || { echo "FAILURES"; exit 1; }
