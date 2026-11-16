#!/usr/bin/env bash
# Offline Hive reliability regression: the legacy-gateway retirement plan and the
# observer's backup / monthly-review logic. No Hive, no database, no network.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
python3 -m unittest discover -s ansible/roles/monitoring/files/hive -p 'test_retire_legacy_gateway.py'
python3 -m unittest discover -s ansible/roles/monitoring/files/hive/observer -p 'test*.py'
echo "test-hive-observer.sh: ok"
