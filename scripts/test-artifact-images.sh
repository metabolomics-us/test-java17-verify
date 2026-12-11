#!/usr/bin/env bash
# test-artifact-images.sh -- roles/artifact_studio and roles/versitygw build their SIF
# from an upstream image pinned by digest. Checks, on the roles' real defaults:
#  * each *_image_ref is pinned by a full sha256 digest (never a tag alone);
#  * each *_sif file name carries that digest's first 12 hex digits;
#  * each role builds only when the file is missing (creates:) and asserts the
#    image's org.opencontainers.image.base.name label equals the ref;
#  * root never acts through a path the service account could swap for a link: the
#    image stat and the home/image directory task use follow: false, the image must
#    be a regular file, the build and the label read run as the service account,
#    and no root task chowns or writes the SIF.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail=0
# Ansible's own interpreter has PyYAML; the system python3 may not.
PY="$(head -1 "$(command -v ansible 2>/dev/null || echo /dev/null)" | sed -n 's/^#! *//p' | awk '{print $1}')"
{ [ -n "$PY" ] && "$PY" -c 'import yaml' 2>/dev/null; } || PY=python3
"$PY" -c 'import yaml' 2>/dev/null || { echo "FAIL: no python with PyYAML found"; exit 1; }
ok(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }

for role in artifact_studio versitygw; do
  d="$ROOT/ansible/roles/$role/defaults/main.yml"
  t="$ROOT/ansible/roles/$role/tasks/main.yml"
  ref=$(sed -n "s/^${role}_image_ref: \"\(.*\)\"$/\1/p" "$d")
  sif=$(sed -n "s/^${role}_sif: .*\/\([^/]*\.sif\)\"$/\1/p" "$d")
  if [[ "$ref" =~ ^docker\.io/[a-z0-9._/-]+@sha256:([0-9a-f]{64})$ ]]; then
    digest="${BASH_REMATCH[1]}"; ok "$role: image ref pinned by digest"
  else
    bad "$role: ${role}_image_ref is not docker.io/<name>@sha256:<64 hex>: '$ref'"; continue
  fi
  case "$sif" in
    *"${digest:0:12}"*) ok "$role: $sif carries the digest" ;;
    *) bad "$role: ${role}_sif '$sif' does not carry ${digest:0:12}" ;;
  esac
  if grep -q "creates: \"{{ ${role}_sif }}\"" "$t"; then ok "$role: builds only when the file is missing"
  else bad "$role: build task has no creates: guard"; fi
  if grep -q "org.opencontainers.image.base.name: ' ~ ${role}_image_ref" "$t"; then ok "$role: asserts the image label"
  else bad "$role: no assertion on the image's base.name label"; fi
  if grep -q "${role}_sif_stat.stat.isreg" "$t"; then ok "$role: refuses a non-regular image file"
  else bad "$role: does not refuse a symlinked image"; fi
  if out=$("$PY" - "$t" "$role" 2>&1 <<'PY'
import sys, yaml
tasks = yaml.safe_load(open(sys.argv[1]))
role = sys.argv[2]
sif, imgdir, user = "{{ %s_sif }}" % role, "{{ %s_images_dir }}" % role, "{{ %s_user }}" % role
def mod(t, name): return t.get("ansible.builtin." + name)
stat = [t for t in tasks if mod(t, "stat") and mod(t, "stat")["path"] == sif]
assert len(stat) == 1 and stat[0]["ansible.builtin.stat"].get("follow") is False, "image stat follows links"
dirs = [t for t in tasks if mod(t, "file") and isinstance(t.get("loop"), list) and any(isinstance(i, dict) and i.get("path") == imgdir for i in t["loop"])]
assert len(dirs) == 1 and mod(dirs[0], "file").get("follow") is False, "image directory task follows links"
assert not [t for t in tasks if mod(t, "file") and mod(t, "file").get("path") == sif], "a root task changes the SIF"
build = [t for t in tasks if mod(t, "shell") and "apptainer build" in mod(t, "shell")]
assert len(build) == 1 and build[0].get("become_user") == user, "the build does not run as the service account"
insp = [t for t in tasks if mod(t, "command") and "inspect" in str(mod(t, "command"))]
assert len(insp) == 1 and insp[0].get("become_user") == user, "the label read does not run as the service account"
PY
); then ok "$role: root never acts through the account's image path"
  else bad "$role: $(echo "$out" | tail -1)"; fi
done
exit $fail
