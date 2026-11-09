#!/usr/bin/env bash
# test-docker-address-pools.sh -- unit tests for the daemon.json address policy.
#
# Why this exists: the role writes /etc/docker/daemon.json on the head and the
# storage nodes. Two failure modes are real and neither is visible at the moment
# it is introduced:
#
#   * replacing daemon.json instead of merging it takes a GPU host's `nvidia`
#     runtime (or anything else this role has never heard of) out of the file,
#     and the host stops being able to start GPU containers until someone
#     notices;
#   * pinning `bip` to a bridge address other than the one docker0 has today
#     does nothing at converge time and then MOVES the bridge the next time
#     Docker restarts for any reason -- which breaks the things that name
#     172.17.0.1 by address, weeks later, far from this commit.
#
# So the decision lives in files/docker-address-policy.py and this file proves
# it. Offline by design: canned daemon.json in, verdict and merged JSON out.
# No Docker, no host, no root.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
P="$ROOT/ansible/roles/docker_networks/files/docker-address-policy.py"
fail=0
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

pass(){ echo "  ok: $1"; }
bad(){ echo "  FAIL: $1"; fail=1; }

verdict(){ # file, extra args -> "rc\noutput"
  local f="$1"; shift
  local out rc
  out="$(python3 "$P" --daemon-json "$f" --pool-base 172.16.0.0/12 --pool-size 24 "$@" 2>&1)"; rc=$?
  printf '%s\n%s' "$rc" "$out"
}

has(){ printf '%s\n' "$1" | grep -qF -- "$2"; }

echo "--- merge preserves what the role does not own ---"
cat > "$TMP/gpu.json" <<'JSON'
{ "live-restore": true,
  "runtimes": { "nvidia": { "path": "nvidia-container-runtime", "runtimeArgs": [] } },
  "log-driver": "json-file",
  "bip": "172.17.0.1/16" }
JSON
res="$(verdict "$TMP/gpu.json")"; rc="${res%%$'\n'*}"; out="${res#*$'\n'}"
[ "$rc" = 0 ] && pass "unpinned converge on a GPU host is not a refusal" || bad "expected rc 0, got $rc: $out"
has "$out" "preserved bip,live-restore,log-driver,runtimes" \
  && pass "reports every foreign key it carried through" \
  || bad "preserved line wrong: $out"
merged="$(python3 "$P" --daemon-json "$TMP/gpu.json" --pool-base 172.16.0.0/12 --pool-size 24 --emit merged)"
printf '%s' "$merged" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["runtimes"]["nvidia"]["path"]=="nvidia-container-runtime", d; assert d["live-restore"] is True, d; assert d["log-driver"]=="json-file", d; assert d["bip"]=="172.17.0.1/16", d; assert d["default-address-pools"]==[{"base":"172.16.0.0/12","size":24}], d' \
  && pass "merged JSON keeps nvidia runtime, live-restore, log-driver and the existing bip" \
  || bad "merged JSON lost or changed a key it does not own: $merged"
if has "$out" 'pools replaced'; then
  bad "a run with no existing pool list claimed to replace one: $out"
else
  pass "no phantom 'replaced' line when there was nothing to replace"
fi
cat > "$TMP/pools.json" <<'JSON'
{ "default-address-pools": [ { "base": "192.168.0.0/16", "size": 20 } ], "live-restore": true }
JSON
res="$(verdict "$TMP/pools.json")"; out="${res#*$'\n'}"
has "$out" 'pools replaced previous=[{"base": "192.168.0.0/16", "size": 20}]' \
  && pass "replacing an existing pool list is reported, with the old value" \
  || bad "an existing pool list was replaced silently: $out"
# A pin that is asked for is a key this run DOES write, so it is not 'preserved'.
res="$(verdict "$TMP/gpu.json" --bip 172.17.0.1/16 --docker0 172.17.0.1/16)"; out="${res#*$'\n'}"
has "$out" "preserved live-restore,log-driver,runtimes" \
  && pass "a pinned bip is reported as written, not preserved" || bad "$out"

echo "--- bip is opt-in, and never invented ---"
echo '{ "live-restore": true }' > "$TMP/plain.json"
res="$(verdict "$TMP/plain.json")"; out="${res#*$'\n'}"
has "$out" "bip none action=absent" && pass "no pin asked, no pin written" || bad "$out"
printf '%s' "$(python3 "$P" --daemon-json "$TMP/plain.json" --pool-base 172.16.0.0/12 --pool-size 24 --emit merged)" \
  | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "bip" not in d, d' \
  && pass "merged JSON carries no bip key when none was asked for" || bad "role invented a bip"

echo "--- a pin must agree with the bridge that exists ---"
res="$(verdict "$TMP/plain.json" --bip 172.17.0.1/16 --docker0 172.17.0.1/16)"; rc="${res%%$'\n'*}"; out="${res#*$'\n'}"
[ "$rc" = 0 ] && has "$out" "action=agrees" && pass "pin matching docker0 is accepted" || bad "rc=$rc $out"
res="$(verdict "$TMP/plain.json" --bip 172.17.0.1/16 --docker0 192.168.99.1/24)"; rc="${res%%$'\n'*}"; out="${res#*$'\n'}"
[ "$rc" = 3 ] && has "$out" "refuse bip_mismatch docker0=192.168.99.1/24 requested=172.17.0.1/16" \
  && pass "pin disagreeing with docker0 refuses the run (exit 3)" \
  || bad "a disagreeing pin was accepted: rc=$rc $out"
has "$out" "next time Docker restarts" && pass "the refusal says when the damage would land" || bad "$out"
res="$(verdict "$TMP/plain.json" --bip 172.17.0.1/16 --docker0 192.168.99.1/24 --bip-force)"; rc="${res%%$'\n'*}"; out="${res#*$'\n'}"
[ "$rc" = 0 ] && has "$out" "action=forced" && pass "--bip-force overrides, and says the bridge moves" || bad "rc=$rc $out"
res="$(verdict "$TMP/plain.json" --bip 172.17.0.1/16 --docker0 "")"; rc="${res%%$'\n'*}"; out="${res#*$'\n'}"
[ "$rc" = 0 ] && has "$out" "docker0=absent action=set" && pass "no bridge yet, so a pin is just a default" || bad "rc=$rc $out"
res="$(verdict "$TMP/gpu.json" --bip 172.30.0.1/16 --docker0 172.17.0.1/16)"; rc="${res%%$'\n'*}"
[ "$rc" = 3 ] && pass "an existing managed bip is still checked against the live bridge" || bad "rc=$rc"

echo "--- the raw 'ip' output form parses to the same decision ---"
res="$(verdict "$TMP/plain.json" --bip 172.17.0.1/16 --docker0-output '0: docker0 <NO-CARRIER,BROADCAST,MULTICAST,UP> mtu 1500 ... inet 172.17.0.1/16 brd 172.17.255.255 scope global docker0')"; rc="${res%%$'\n'*}"; out="${res#*$'\n'}"
[ "$rc" = 0 ] && has "$out" "action=agrees" && pass "ip -o output form agrees" || bad "rc=$rc $out"
res="$(verdict "$TMP/plain.json" --bip 172.17.0.1/16 --docker0-output '3: docker0 <BROADCAST,MULTICAST,UP> mtu 1500 ... inet 10.77.0.1/16 brd 10.77.255.255 scope global docker0')"; rc="${res%%$'\n'*}"
[ "$rc" = 3 ] && pass "ip -o output form disagrees -> refuse" || bad "rc=$rc"
res="$(verdict "$TMP/plain.json" --bip 172.17.0.1/16 --docker0-output 'Cannot find device "docker0"')"; rc="${res%%$'\n'*}"
[ "$rc" = 0 ] && pass "a host with no docker0 line is treated as no bridge" || bad "rc=$rc"
res="$(verdict "$TMP/plain.json" --bip 172.17.0.1/16 --docker0-output '' --ip-rc 2)"; rc="${res%%$'\n'*}"; out="${res#*$'\n'}"
[ "$rc" = 3 ] && has "$out" "refuse docker0_unreadable ip_rc=2" \
  && pass "a host that cannot answer 'ip' is NOT read as having no bridge" || bad "rc=$rc $out"
res="$(verdict "$TMP/plain.json" --docker0-output '' --ip-rc 2)"; rc="${res%%$'\n'*}"
[ "$rc" = 0 ] && pass "an unreadable bridge does not block a pool-only change" || bad "rc=$rc"

echo "--- a broken daemon.json is never rewritten ---"
printf '{ "live-restore": true,, }' > "$TMP/broken.json"
res="$(verdict "$TMP/broken.json")"; rc="${res%%$'\n'*}"; out="${res#*$'\n'}"
[ "$rc" = 3 ] && has "$out" "refuse daemon_json_unparseable" \
  && pass "unparseable daemon.json refuses instead of overwriting" || bad "rc=$rc $out"
printf '[1,2,3]' > "$TMP/array.json"
res="$(verdict "$TMP/array.json")"; rc="${res%%$'\n'*}"; out="${res#*$'\n'}"
[ "$rc" = 3 ] && has "$out" "not an object" && pass "a non-object daemon.json refuses too" || bad "rc=$rc $out"
: > "$TMP/empty.json"
res="$(verdict "$TMP/empty.json")"; rc="${res%%$'\n'*}"
[ "$rc" = 0 ] && pass "an empty file is the empty-config case, not a failure" || bad "rc=$rc"
res="$(verdict "$TMP/does-not-exist.json")"; rc="${res%%$'\n'*}"; out="${res#*$'\n'}"
[ "$rc" = 0 ] && has "$out" "preserved nothing" && pass "absent daemon.json (fresh install) is fine" || bad "rc=$rc $out"
python3 "$P" --daemon-json "$TMP/does-not-exist.json" --pool-base 172.16.0.0/12 --pool-size 24 --emit merged \
  | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d=={"default-address-pools":[{"base":"172.16.0.0/12","size":24}]}, d' \
  && pass "fresh install writes exactly the pool key" || bad "fresh install merged JSON wrong"

echo "--- the pool is always named, whatever else happens ---"
for case in "--docker0 172.17.0.1/16" "--bip 172.17.0.1/16 --docker0 172.17.0.1/16" ""; do
  # shellcheck disable=SC2086
  python3 "$P" --daemon-json "$TMP/plain.json" --pool-base 172.16.0.0/12 --pool-size 24 $case --emit merged \
    | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["default-address-pools"]==[{"base":"172.16.0.0/12","size":24}], d' \
    && pass "pools set with [$case]" || bad "pools missing with [$case]"
done
python3 "$P" --daemon-json "$TMP/plain.json" --pool-base 10.0.0.0/8 --pool-size 20 --emit merged \
  | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["default-address-pools"]==[{"base":"10.0.0.0/8","size":20}], d' \
  && pass "base and size come from variables, not a constant" || bad "pool variables ignored"

[ "$fail" = 0 ] && echo "PASS: docker address policy" || { echo "FAILURES: docker address policy"; exit 1; }
