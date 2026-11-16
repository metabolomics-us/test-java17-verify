#!/usr/bin/env bash
# Offline regression for the Donbot GPU metric publisher: nvidia-smi output parsing and
# node_exporter textfile rendering from fixtures. No GPU, no host access.
set -euo pipefail
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$repo_root"
python3 -m unittest discover -s ansible/roles/monitoring/files/donbot -p 'test*.py'
echo "test-donbot-gpu.sh: ok"
