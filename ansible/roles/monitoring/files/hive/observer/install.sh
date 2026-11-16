#!/usr/bin/env bash
set -euo pipefail
source_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
runtime_dir="$HOME/.local/libexec/hive-observer"
unit_dir="$HOME/.config/systemd/user"
state_dir="$HOME/.local/state/hive-observer"
test -r "$HOME/.agents/skills/ucd-hpc/scripts/hpc-ssh.sh"
install -d -m 700 "$runtime_dir" "$state_dir"
mkdir -p "$unit_dir"
install -m 700 "$source_dir/hive_observer.py" "$source_dir/probe.sh" "$runtime_dir/"
install -m 644 "$source_dir/hive-observer.service" "$source_dir/hive-observer.timer" "$unit_dir/"
if [[ -f "$source_dir/backup_history.py" ]]; then
    install -m 700 "$source_dir/backup_history.py" "$runtime_dir/"
    install -m 644 "$source_dir/hive-observer-backup.service" "$source_dir/hive-observer-backup.timer" "$unit_dir/"
fi
install -m 700 "$source_dir/monthly_review.py" "$runtime_dir/"
install -m 644 "$source_dir/hive-observer-review.service" "$source_dir/hive-observer-review.timer" "$unit_dir/"
systemctl --user daemon-reload
printf '%s\n' 'Installed Hive observer. Enable with: systemctl --user enable --now hive-observer.timer'
