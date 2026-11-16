#!/usr/bin/env bash
# Offline regression for the Kuma compute-state pusher (collect.py): metric rendering
# and failure handling against fixtures. No Kuma, no network.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
python3 -m unittest discover -s ansible/roles/kuma_compute_push/tests -p 'test*.py'
echo "test-kuma-compute-push.sh: ok"
