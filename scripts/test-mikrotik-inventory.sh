#!/usr/bin/env bash
# Offline regression for the MikroTik inventory collector: no SSH, no router
# credentials, no live services. Split out of PR #206's test-observability.sh so the
# harness travels with the code it covers.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
python3 -m unittest discover -s ansible/roles/monitoring/files -p 'test_mikrotik_inventory.py'
echo "test-mikrotik-inventory.sh: ok"
