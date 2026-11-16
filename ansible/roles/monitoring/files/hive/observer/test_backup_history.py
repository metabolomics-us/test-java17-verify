import os
import hashlib
from pathlib import Path
import sqlite3
import shlex
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import backup_history


class BackupTests(unittest.TestCase):
    def test_consistent_backup_includes_committed_wal_and_is_private(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            source = root / 'observations.sqlite3'
            with sqlite3.connect(source) as live:
                live.execute('PRAGMA journal_mode=WAL')
                live.execute('CREATE TABLE samples (value TEXT)')
                live.execute('CREATE TABLE incidents (id INTEGER)')
                live.execute("INSERT INTO samples VALUES ('recorded')")
                live.commit()
                remote_home = root / 'remote'
                remote_home.mkdir()
                run = subprocess.run

                def publish(command, **kwargs):
                    self.assertEqual(command[0], 'ssh')
                    self.assertIn('StrictHostKeyChecking=yes', command)
                    self.assertEqual(command[-2], 'whiteale')
                    return run([sys.executable, '-c', backup_history.WRITER, *shlex.split(command[-1])[-2:]],
                               env={**os.environ, 'HOME': str(remote_home)}, **kwargs)

                with patch.object(backup_history.subprocess, 'run', side_effect=publish):
                    backup_history.backup(source)
            target = remote_home / '.local/state/hive-observer/history.sqlite3'
            with sqlite3.connect(target) as archived:
                self.assertEqual(archived.execute('SELECT value FROM samples').fetchall(), [('recorded',)])
            self.assertEqual(target.stat().st_mode & 0o777, 0o600)

    def test_invalid_remote_input_preserves_previous_backup(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            directory = home / '.local/state/hive-observer'
            directory.mkdir(parents=True)
            target = directory / 'history.sqlite3'
            target.write_bytes(b'previous backup')
            result = subprocess.run([sys.executable, '-c', backup_history.WRITER, '16', hashlib.sha256(b'invalid database').hexdigest()],
                                    input=b'invalid database', capture_output=True,
                                    env={**os.environ, 'HOME': str(home)})
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(target.read_bytes(), b'previous backup')
            self.assertEqual(list(directory.iterdir()), [target])

    def test_empty_remote_input_preserves_previous_backup(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            directory = home / '.local/state/hive-observer'
            directory.mkdir(parents=True)
            target = directory / 'history.sqlite3'
            target.write_bytes(b'previous backup')
            result = subprocess.run([sys.executable, '-c', backup_history.WRITER, '0', hashlib.sha256(b'').hexdigest()],
                                    input=b'', capture_output=True,
                                    env={**os.environ, 'HOME': str(home)})
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(target.read_bytes(), b'previous backup')

    def test_missing_source_does_not_create_empty_archive(self):
        with tempfile.TemporaryDirectory() as temporary:
            source = Path(temporary) / 'absent.sqlite3'
            with self.assertRaises(FileNotFoundError):
                backup_history.backup(source)
            self.assertFalse(source.exists())


if __name__ == '__main__':
    unittest.main()
