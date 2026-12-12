#!/usr/bin/env bash
#
# test-sshd-penalty-gate.sh — PerSourcePenaltyExemptList exists only from OpenSSH 9.8; an older sshd
# refuses to start on it. Both writers of 99-hardening.conf gate it on the installed version:
#   * the head kickstart %post (rpm -q openssh-server), run here verbatim against a fake rpm;
#   * the common role's set_fact expression, rendered here with ansible against sample `sshd -V` output.
# Each must emit the line on >= 9.8, omit it below, and (kickstart) put it before the Match block.
set -uo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$DIR/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
fail=0
ok(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }

KS="$ROOT/provision/kickstart/head-kvm-node-12.ks"
# The kickstart block: from the hardening heredoc through its chmod, with the absolute path redirected.
awk '/^cat > \/etc\/ssh\/sshd_config.d\/99-hardening.conf/{p=1} p{print} /^chmod 600 \/etc\/ssh\/sshd_config.d\/99-hardening.conf/{exit}' "$KS" \
  | sed "s#/etc/ssh/sshd_config.d/99-hardening.conf#$TMP/out.conf#g" > "$TMP/block.sh"
grep -q 'rpm -q' "$TMP/block.sh" || bad "kickstart block extracted (rpm gate present)"

if sed --version >/dev/null 2>&1; then   # the kickstart runs GNU sed (Rocky); BSD sed's `i` differs
  for case in "8.7p1:absent" "9.8p1:present" "9.9p1:present" "10.0p2:present" ":absent"; do
    ver=${case%%:*}; want=${case#*:}
    mkdir -p "$TMP/bin"; printf '#!/bin/sh\n[ -n "%s" ] && printf "%%s" "%s" || exit 1\n' "$ver" "$ver" > "$TMP/bin/rpm"; chmod +x "$TMP/bin/rpm"
    rm -f "$TMP/out.conf"; PATH="$TMP/bin:$PATH" bash "$TMP/block.sh"
    if grep -q '^PerSourcePenaltyExemptList ' "$TMP/out.conf"; then got=present; else got=absent; fi
    [ "$got" = "$want" ] && ok "kickstart openssh '${ver:-none}': directive $want" || bad "kickstart openssh '${ver:-none}': directive $got, want $want"
    if [ "$got" = present ]; then
      pl=$(grep -n '^PerSourcePenaltyExemptList ' "$TMP/out.conf" | cut -d: -f1); ml=$(grep -n '^Match ' "$TMP/out.conf" | cut -d: -f1)
      [ "$pl" -lt "$ml" ] && ok "kickstart '${ver}': directive before the Match block" || bad "kickstart '${ver}': directive after Match"
    fi
  done
else
  echo "  skip: kickstart cases need GNU sed (the %post runs on Rocky)"
fi

# The common role's expression, rendered by ansible itself.
if command -v ansible-playbook >/dev/null 2>&1; then
  expr=$(sed -n '/sshd_penalty_exempt_line: >-/,/tags: \[sshd\]/p' "$ROOT/ansible/roles/common/tasks/main.yml" | sed '1d;$d')
  [ -n "$expr" ] || bad "role expression found"
  cat > "$TMP/play.yml" <<PLAY
- hosts: localhost
  gather_facts: false
  become: false   # the repo's ansible.cfg may enable become; CI containers have no sudo
  vars: {ssh_trusted_sources: ["192.168.5.0/24"]}
  tasks:
    - set_fact:
        sshd_penalty_exempt_line: >-
$(printf '%s\n' "$expr" | sed 's/^/    /')
      vars: {sshd_version_out: {stdout: "{{ lookup('env','SSHD_V') }}"}}
    - copy: {content: "{{ sshd_penalty_exempt_line }}", dest: "$TMP/line"}
PLAY
  for case in "OpenSSH_8.7p1, OpenSSL 3.0.7:absent" "OpenSSH_9.9p1, OpenSSL 3.5.8:present" "OpenSSH_10.0p2:present" "unknown option -- V:absent"; do
    v=${case%:*}; want=${case##*:}
    if ! ANSIBLE_BECOME=false SSHD_V="$v" ansible-playbook -i localhost, -c local -e ansible_python_interpreter="$(command -v python3)" "$TMP/play.yml" >"$TMP/ans.log" 2>&1; then
      bad "role expression renders for '$v'"; sed 's/^/      | /' "$TMP/ans.log" | tail -15; continue
    fi
    grep -q '^PerSourcePenaltyExemptList ' "$TMP/line" && got=present || got=absent
    [ "$got" = "$want" ] && ok "role '$v': directive $want" || bad "role '$v': directive $got, want $want"
  done
else
  echo "  skip: role expression cases need ansible-playbook"
fi

[ "$fail" = 0 ] && echo "test-sshd-penalty-gate.sh: PASSED" || { echo "test-sshd-penalty-gate.sh: FAILED"; exit 1; }
