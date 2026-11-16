#!/usr/bin/env python3
"""Consistent private SQLite backup to Whiteale, outside Hive/Quobyte."""
import argparse
import hashlib
import os
from pathlib import Path
import shlex
import sqlite3
import subprocess
import tempfile

WRITER = """import hashlib, os, pathlib, sys, tempfile
root = pathlib.Path.home() / '.local/state/hive-observer'
root.mkdir(parents=True, exist_ok=True, mode=0o700)
os.chmod(root, 0o700)
fd, temporary = tempfile.mkstemp(prefix='.history-', dir=root)
try:
    with os.fdopen(fd, 'wb') as target:
        while True:
            chunk = sys.stdin.buffer.read(1048576)
            if not chunk:
                break
            target.write(chunk)
        target.flush()
        os.fsync(target.fileno())
    if pathlib.Path(temporary).stat().st_size != int(sys.argv[1]):
        raise ValueError('incomplete history transfer')
    with open(temporary, 'rb') as received:
        if received.read(16) != b'SQLite format 3\\x00':
            raise ValueError('missing SQLite header')
        received.seek(0)
        if hashlib.sha256(received.read()).hexdigest() != sys.argv[2]:
            raise ValueError('history digest mismatch')
    import sqlite3
    database = sqlite3.connect('file:' + temporary + '?mode=ro', uri=True)
    try:
        tables = {row[0] for row in database.execute("SELECT name FROM sqlite_master WHERE type='table'")}
        if not {'samples', 'incidents'} <= tables:
            raise ValueError('missing history schema')
        if database.execute('PRAGMA quick_check').fetchone()[0] != 'ok':
            raise ValueError('invalid history backup')
    finally:
        database.close()
    os.replace(temporary, root / 'history.sqlite3')
finally:
    if os.path.exists(temporary):
        os.unlink(temporary)
"""


def backup(source, host='whiteale'):
    source = Path(source).resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix='hive-history-backup-') as directory:
        target = Path(directory) / 'history.sqlite3'
        with sqlite3.connect(source.as_uri() + '?mode=ro', uri=True, timeout=10) as original:
            with sqlite3.connect(target) as copy:
                original.backup(copy, pages=256, sleep=0.05)
                if copy.execute('PRAGMA quick_check').fetchone()[0] != 'ok':
                    raise ValueError('invalid source history')
        os.chmod(target, 0o600)
        digest = hashlib.sha256(target.read_bytes()).hexdigest()
        command = 'python3 -c ' + shlex.quote(WRITER) + ' ' + str(target.stat().st_size) + ' ' + digest
        with target.open('rb') as stream:
            subprocess.run(['ssh', '-o', 'BatchMode=yes', '-o', 'StrictHostKeyChecking=yes',
                            '-o', 'ConnectTimeout=10', '-o', 'ForwardAgent=no', host,
                            command], stdin=stream,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           timeout=120, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--database', type=Path,
                        default=Path.home() / '.local/state/hive-observer/observations.sqlite3')
    args = parser.parse_args()
    backup(args.database)


if __name__ == '__main__':
    main()
