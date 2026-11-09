#!/bin/bash
# The CI gate for fiehnlab-slurm-cluster: scripts/test-all.sh -- the repo's own
# pre-merge gate -- run on a pinned toolchain, with nothing optional.
#
# What test-all.sh covers: every offline shell test harness (scripts/test-*.sh),
# `ansible-playbook --syntax-check` on site.yml and every standalone playbook,
# ansible-lint (ansible/.ansible-lint), shellcheck -S warning + `bash -n` on
# every tracked *.sh, and py_compile on every tracked *.py.
#
# NO SECRETS. The Ansible vault (ansible/group_vars/all/vault.yml) is never
# decrypted here and there is no vault password in CI. ansible.cfg names a
# vault_password_file, and ansible-core refuses to start at all when that file
# is missing -- even for --syntax-check, which never reads a vault. So the gate
# runs ansible with a copy of ansible.cfg that has exactly that one line
# removed (asserted below, so any other setting the repo adds is still in
# force). Nothing that needs the vault's CONTENTS can pass here: it fails with
# "Attempting to decrypt but no vault secrets found". That is the point.
#
# NOT CHECKED HERE: anything that talks to a host. No playbook is run against
# the cluster, nginx -t is not available, and templates are only syntax-checked
# as part of their playbooks, never rendered with real vars.
#
# TOOLCHAIN. The head (whiteale) runs ansible-core 2.14.18 from Rocky 9's dnf,
# so that is what the gate runs. 2.14 predates Python 3.12, and its
# ansible-galaxy cannot talk to Galaxy on 3.12+ (http.client dropped cert_file),
# while the CI image ships only Python 3.13 -- so a pinned uv fetches a pinned
# CPython 3.11 and the rest comes from ops/ci/requirements-ci.txt, frozen.
# Collections come from ansible/requirements.yml, exactly as the head should
# install them: a role that uses a collection missing from that file fails the
# syntax-check (that is how community.crypto was found missing).
#
# RUN IT LOCALLY: `bash ops/ci/woodpecker-gates.sh` from a clean checkout.
set -euo pipefail

UV_VERSION=0.11.16
PYTHON_VERSION=3.11.15

journal=""
for candidate in "${WOODPECKER_JOURNAL_DIR:-}" /home/wohlgemuth/woodpecker/logs; do
  [ -n "$candidate" ] || continue
  if mkdir -p "$candidate" 2>/dev/null && [ -w "$candidate" ]; then
    journal="$candidate/fiehnlab-slurm-cluster-gates-${CI_COMMIT_SHA:-local}-$(date +%s).log"
    break
  fi
done

# A scratch directory this run owns: HOME, the uv/python install, the venv and
# the collections. Not a shared cache under /tmp -- several agents share a
# node's /tmp, and a cache another run is rewriting is a flake nobody can
# reproduce.
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/fsc-gates-XXXXXX")
trap 'rm -rf "$SCRATCH"' EXIT
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# The run goes through a PIPELINE, not `exec > >(tee ...)`: a script that fails
# in seconds must not exit before tee drains, or the agent records nothing.
main() {
  # ansible refuses to start on non-blocking stdio ("Ansible requires blocking
  # IO"); an inherited non-blocking stdin is enough to trip it.
  exec </dev/null
  cd "$REPO"
  echo "commit:  ${CI_COMMIT_SHA:-<local>} ($(git rev-parse --short HEAD 2>/dev/null || echo '?'))"
  step() { echo; echo "=== $* ==="; }

  export HOME="$SCRATCH/home"
  mkdir -p "$HOME"
  export XDG_CACHE_HOME="$SCRATCH/cache" XDG_DATA_HOME="$SCRATCH/data"
  export UV_CACHE_DIR="$SCRATCH/uv-cache" UV_PYTHON_INSTALL_DIR="$SCRATCH/python"
  export PIP_DISABLE_PIP_VERSION_CHECK=1 PIP_NO_INPUT=1
  # ansible-core exits at start-up ("could not initialize the preferred
  # locale") when the step inherits a locale the image does not have; C.UTF-8
  # is built into glibc and always present.
  export LANG=C.UTF-8 LC_ALL=C.UTF-8

  step "toolchain: uv $UV_VERSION, CPython $PYTHON_VERSION, ops/ci/requirements-ci.txt"
  python3 -m venv "$SCRATCH/uv-venv"
  "$SCRATCH/uv-venv/bin/pip" install -q "uv==$UV_VERSION"
  uv="$SCRATCH/uv-venv/bin/uv"
  "$uv" python install -q "$PYTHON_VERSION"
  "$uv" venv -q --python "$PYTHON_VERSION" "$SCRATCH/venv"
  "$uv" pip install -q --python "$SCRATCH/venv/bin/python" -r ops/ci/requirements-ci.txt
  PATH="$SCRATCH/venv/bin:$PATH"
  export PATH
  have_py="$(python3 -c 'import platform; print(platform.python_version())')"
  [ "$have_py" = "$PYTHON_VERSION" ] || { echo "FATAL: venv python is $have_py, want $PYTHON_VERSION" >&2; exit 1; }
  # Captured, then trimmed: `tool --version | head -1` under pipefail dies of
  # SIGPIPE whenever the tool prints more than head reads.
  v=$(ansible-playbook --version); echo "${v%%$'\n'*}"
  v=$(ansible-lint --nocolor --version); echo "${v%%$'\n'*}"
  v=$(shellcheck --version); echo "shellcheck $(sed -n 's/^version: //p' <<<"$v")"

  step "ansible config without the vault password file"
  cfg="$SCRATCH/ansible.cfg"
  sed '/^vault_password_file[[:space:]]*=/d' ansible/ansible.cfg > "$cfg"
  removed=$(( $(wc -l < ansible/ansible.cfg) - $(wc -l < "$cfg") ))
  [ "$removed" -eq 1 ] || { echo "FATAL: expected to drop exactly 1 line (vault_password_file) from ansible.cfg, dropped $removed" >&2; exit 1; }
  # The copy lives outside the repo, so its relative paths would resolve
  # against the scratch dir; pin the two the repo's config sets.
  export ANSIBLE_CONFIG="$cfg"
  export ANSIBLE_ROLES_PATH="$REPO/ansible/roles"
  export ANSIBLE_INVENTORY="$REPO/ansible/inventory/hosts.ini"
  # Pin the collections path too. Without it ansible-galaxy installs into
  # $HOME/.ansible/collections by default while ansible-lint, running isolated,
  # prepends its OWN ansible-compat cache and downloads a second copy there --
  # so that copy wins resolution, and a Galaxy outage fails the gate even though
  # the collections were already installed (issue #221). Naming one directory
  # makes the install below the only collection fetch in the whole gate.
  export ANSIBLE_COLLECTIONS_PATH="$HOME/.ansible/collections"
  export ANSIBLE_FORCE_COLOR=0 ANSIBLE_NOCOLOR=1 NO_COLOR=1
  diff ansible/ansible.cfg "$cfg" || true

  step "collections (ansible/requirements.yml)"
  # Up to 3 attempts. Galaxy redirects artifact downloads to a dual-stack S3
  # host; when the IPv4 connect from a compute node fails transiently, Python
  # falls through to the IPv6 addresses, which have no route here, and the
  # whole install dies with "Network is unreachable" (pipeline 2, 2026-09-23;
  # the same URL fetched fine from the same node minutes later). A retry cannot
  # hide a real problem: a missing or unresolvable collection fails all three.
  for attempt in 1 2 3; do
    ( cd ansible && ansible-galaxy collection install -r requirements.yml ) && break
    [ "$attempt" -lt 3 ] || { echo "FATAL: collection install failed 3 times" >&2; exit 1; }
    echo "collection install attempt $attempt failed; retrying in 10s"
    sleep 10
  done
  # ansible-lint runs --offline from here on (scripts/test-all.sh), so nothing
  # later may depend on a download. Assert the collections are really present
  # here, where the message names the cause, rather than letting lint report 30
  # unresolved-module violations that look like a broken playbook.
  missing_colls=""
  for coll in ansible.posix community.general community.mysql community.crypto; do
    [ -d "$ANSIBLE_COLLECTIONS_PATH/ansible_collections/${coll//./\/}" ] || missing_colls="$missing_colls $coll"
  done
  [ -z "$missing_colls" ] || { echo "FATAL: absent after install:$missing_colls" >&2; exit 1; }
  echo "ok: collections present in $ANSIBLE_COLLECTIONS_PATH"

  step "scripts/test-all.sh (STRICT_TOOLS=1)"
  STRICT_TOOLS=1 bash scripts/test-all.sh

  echo
  echo "GATES PASSED"
}

if [ -n "$journal" ]; then
  echo "journal: $journal"
  main 2>&1 | tee -a "$journal"
  exit "${PIPESTATUS[0]}"
fi
main
