#!/usr/bin/env bash
set -euo pipefail
source_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
install -d -m 0700 "$HOME/.local/libexec/donbot-gpu"
install -d -m 0700 "$HOME/.config/systemd/user"
install -m 0700 "$source_dir/publish_gpu_metrics.py" "$HOME/.local/libexec/donbot-gpu/publish_gpu_metrics.py"
install -m 0644 "$source_dir/donbot-gpu-metrics.service" "$source_dir/donbot-gpu-metrics.timer" "$HOME/.config/systemd/user/"
systemctl --user daemon-reload
systemctl --user enable --now donbot-gpu-metrics.timer
systemctl --user start donbot-gpu-metrics.service
