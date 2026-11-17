#!/usr/bin/env bash
#
# test-flasheic-parity.sh -- the flasheic files this repo carries must stay
# byte-identical to their source in metabolomics-us/flasheic (deploy/whiteale/).
#
#   nginx/*              copied from flasheic main 3ea608b
#   nginx/conf.d/flasheic-site.inc  from flasheic #169 (f137443): SPA route /docs/mcp
#   overlay/*, telemetry/*  copied from flasheic feat/whiteale-docker-images 697e8e5 (#165)
#
# A deliberate refresh is: copy the new files, update the sums below and the
# commits above, in one commit. A drift fails here instead of on the head.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
R="$ROOT/ansible/roles"
python3 - "$R" <<'PY'
import hashlib, sys
r = sys.argv[1]
want = {
 "flasheic_telemetry/files/flasheic-telemetry-collector.service": "d9e946a3028d5e635077af0514ac59c9fee7228d875da9c67816e935862ce4bf",
 "flasheic_telemetry/files/flasheic-telemetry-collector.timer": "659bb9a4f33a6324c59fec921236d83a7cb8458f0ae5d0e73f6916b5732756e1",
 "flasheic_nodes/files/flasheic.service": "c24ca0c9c049ef44da84f1e95f1fd16212c745fa983afdd93f65fae94ba228c7",
 "flasheic_nodes/files/flasheic-tmpfiles.conf": "01ba74a850e44edf8b0125c96c6a28a8fa49318e8901d13c45d7d55feb3feaae",
 "nginx/files/conf.d/flasheic.conf": "a87baedb3038dda10dd0f9b9d6ad165f1861629580afc4fab83177c55106257c",
 "nginx/files/conf.d/flasheic-site.inc": "b5b5c004022ebf939166a4f5d90bb3857a2f185244fd8c5cb0c791f9786cb8e1",
 "nginx/files/conf.d/flasheic-site-headers.inc": "056901cfc49789d856b917811e2ad7d172acc06ba7b43d286e66a600cfb63c9b",
 "nginx/files/conf.d/flasheic-ratelimit.conf": "4987717f48f713a0a85e8562108b6b5113f5b0efcd2aabf4158ef84a66ac7abd",
 "nginx/files/conf.d/flasheic-admin.inc": "28ec79f0de45076031def709d8fb901b38c042eeebc623bab05c86538301e207",
}
bad = 0
for path, sha in want.items():
    got = hashlib.sha256(open(f"{r}/{path}", "rb").read()).hexdigest()
    if got == sha:
        print(f"  ok: {path}")
    else:
        bad = 1
        print(f"  FAIL: {path} differs from the flasheic copy (sha256 {got})")
sys.exit(bad)
PY
rc=$?
[ $rc -eq 0 ] && echo "test-flasheic-parity.sh: ok" || echo "test-flasheic-parity.sh: FAILED"
exit $rc
