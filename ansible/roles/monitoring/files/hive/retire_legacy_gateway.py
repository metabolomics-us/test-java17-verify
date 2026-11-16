#!/usr/bin/env python3
"""Retire only the deliberately disabled Hive Go gateway monitoring target.

No scheduler, process, service, history or TSDB changes. Run --apply once on the
login node, then validate/reload Prometheus in its existing CPU allocation.
Private backups preserve every original; stdout contains paths only.
"""

import argparse
import os
from pathlib import Path
import re
import stat
import tempfile

import yaml

ROOT = Path("/quobyte/metabolomicsgrp/it/llm/monitoring")
RETIRED = (
    "  # Legacy Go gateway intentionally retired; Rust and worker discovery remain.\n"
)


def retire_scrape(content):
    parsed = yaml.safe_load(content)
    jobs = parsed["scrape_configs"]
    old = [job for job in jobs if job["job_name"] == "iw-gateway"]
    if not old:
        return content
    if len(old) != 1 or old[0].get("metrics_path") != "/iw/metrics":
        raise ValueError("Unexpected legacy Go scrape configuration")
    node = yaml.compose(content)
    job_nodes = next(
        value for key, value in node.value if key.value == "scrape_configs"
    )
    index = next(i for i, job in enumerate(jobs) if job["job_name"] == "iw-gateway")
    selected = job_nodes.value[index]
    # YAML start marks point after the list dash. Preserve comments and every
    # other field byte-for-byte, and verify the resulting semantic difference.
    start = content.rfind("\n", 0, selected.start_mark.index) + 1
    end = selected.end_mark.index
    # A following job's start mark points after its dash too; the previous
    # mapping ends at that dash. Keep the complete following line intact.
    if end < len(content) and content[end : end + 1] == "-":
        end = content.rfind("\n", 0, end) + 1
    revised = content[:start] + content[end:]
    expected = dict(parsed)
    expected["scrape_configs"] = [
        job for job in jobs if job["job_name"] != "iw-gateway"
    ]
    if yaml.safe_load(revised) != expected:
        raise ValueError("Refusing a change outside the legacy scrape")
    return revised


def retire_discovery(content):
    if RETIRED in content:
        if "state/gateway-url" in content:
            raise ValueError("Retired discovery still references the Go gateway")
        return content
    pattern = r"(?m)^  # --- gateway target, from \$L/state/gateway-url.*?^  # --- the RUST gateway,"
    result, count = re.subn(
        pattern, RETIRED + "\n  # --- the RUST gateway,", content, flags=re.S
    )
    if count != 1 or "state/gateway-url" in result:
        raise ValueError("Unexpected discovery script layout")
    return result


def replace(path, content, backup=False):
    metadata = path.stat()
    fd, temporary = tempfile.mkstemp(
        prefix=path.name + ".before-go-retirement."
        if backup
        else path.name + ".retirement.",
        dir=path.parent,
    )
    try:
        with os.fdopen(fd, "w") as output:
            os.fchmod(
                output.fileno(), 0o600 if backup else stat.S_IMODE(metadata.st_mode)
            )
            output.write(content)
            output.flush()
            os.fsync(output.fileno())
        if not backup:
            os.replace(temporary, path)
        return Path(temporary)
    except BaseException:
        Path(temporary).unlink(missing_ok=True)
        raise


def apply(root, write=False):
    changes = []
    for name, transform in (
        ("prometheus.yml", retire_scrape),
        ("prometheus.runtime.yml", retire_scrape),
        ("bin/refresh-targets.sh", retire_discovery),
    ):
        path = root / name
        if path.is_symlink() or not path.is_file():
            raise ValueError("Expected ordinary monitoring source file")
        original = path.read_text()
        revised = transform(original)
        if revised != original:
            changes.append((path, original, revised))
    backups = []
    if write:
        for path, original, revised in changes:
            backups.append(replace(path, original, backup=True))
        completed = []
        try:
            for path, original, revised in changes:
                replace(path, revised)
                completed.append((path, original))
        except BaseException:
            for path, original in reversed(completed):
                replace(path, original)
            raise
    return changes, backups


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apply", action="store_true")
    args = parser.parse_args()
    changes, backups = apply(ROOT, write=args.apply)
    print("Changed" if args.apply else "Would change", len(changes), "files")
    for path in backups:
        print("Backup:", path)


if __name__ == "__main__":
    main()
