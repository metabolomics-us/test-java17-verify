#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 -m unittest discover -s ansible/roles/mcp_portal/tests -p test_publish.py
