#!/usr/bin/env python3
"""Add Hive rules without replacing live scrape configuration."""
import argparse
import datetime
import os
from pathlib import Path
import re
import subprocess
import tempfile
import yaml


def write(path, data, mode, uid, gid):
    fd, temporary = tempfile.mkstemp(prefix='.hive-rules-', dir=path.parent)
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(data)
            stream.flush()
            os.fchmod(stream.fileno(), mode)
            os.fchown(stream.fileno(), uid, gid)
            os.fsync(stream.fileno())
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def install(source):
    config = Path('/etc/prometheus/prometheus.yml')
    rules = Path('/etc/prometheus/hive-reliability-rules.yml')
    original = config.read_bytes()
    current = yaml.safe_load(original)
    paths = current.get('rule_files')
    if not isinstance(paths, list) or not all(isinstance(p, str) for p in paths):
        raise ValueError('unexpected rule_files configuration')
    updated = original
    if str(rules) not in paths:
        updated, count = re.subn(rb'(?m)^rule_files:[ \t]*$',
                                 b'rule_files:\n  - ' + str(rules).encode(), original)
        if count != 1:
            raise ValueError('expected one block-form rule_files declaration')
    candidate = source.read_bytes()
    if updated == original and rules.exists() and rules.read_bytes() == candidate:
        print('Hive rules unchanged')
        return
    subprocess.run(['promtool', 'check', 'rules', str(source)], check=True,
                   stdout=subprocess.DEVNULL)
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%dT%H%M%S%fZ')
    backup = config.with_name(config.name + '.before-hive-reliability-' + stamp)
    write(backup, original, 0o600, 0, 0)
    previous = rules.read_bytes() if rules.exists() else None
    info = config.stat()
    try:
        write(rules, candidate, 0o644, 0, 0)
        write(config, updated, info.st_mode & 0o777, info.st_uid, info.st_gid)
        subprocess.run(['promtool', 'check', 'config', str(config)], check=True,
                       stdout=subprocess.DEVNULL)
        subprocess.run(['systemctl', 'reload', 'prometheus'], check=True)
    except BaseException:
        write(config, original, info.st_mode & 0o777, info.st_uid, info.st_gid)
        if previous is None:
            rules.unlink(missing_ok=True)
        else:
            write(rules, previous, 0o644, 0, 0)
        subprocess.run(['systemctl', 'reload', 'prometheus'], check=False)
        raise
    print('Hive rules installed; previous scrape configuration retained; protected backup:', backup)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('rules', type=Path)
    install(parser.parse_args().rules)
