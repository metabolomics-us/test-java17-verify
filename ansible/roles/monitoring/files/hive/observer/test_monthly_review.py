import json
from pathlib import Path
import tempfile
import unittest

import hive_observer as observer
import monthly_review as review


def stamp(month):
    return observer.month_start(month)


def sample(at, result='success', used=100, policy=True):
    return {'timestamp': at,
            'checks': {name: {'result': result, 'duration_seconds': 2.0} for name in observer.CHECKS},
            'values': {'quota_used_bytes': used},
            'node_policy': {'desired_hosts': ['hive-as47'], 'quarantined_hosts': ['hive-as47']}
            if policy else None}


class MonthlyReviewTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.db = observer.open_archive(self.root)
        self.addCleanup(self.db.close)

    def test_empty_archive_does_not_fabricate_history(self):
        self.assertEqual(review.generate(self.root, stamp('2026-11')), [])
        self.assertFalse((self.root / 'reports/2026-10.json').exists())

    def test_missing_archive_is_not_created(self):
        missing = self.root / 'absent'
        with self.assertRaises(FileNotFoundError):
            review.generate(missing, stamp('2026-11'))
        self.assertFalse(missing.exists())

    def test_completed_utc_month_and_catchup_includes_empty_gap(self):
        observer.archive(self.db, sample(stamp('2026-10') + 300))
        self.assertEqual(review.generate(self.root, stamp('2026-11') - 1), [])
        self.assertEqual(review.generate(self.root, stamp('2026-12')), ['2026-10', '2026-11'])
        october = json.loads((self.root / 'reports/2026-10.json').read_text())
        november = json.loads((self.root / 'reports/2026-11.json').read_text())
        self.assertEqual(october['summary']['samples'], 1)
        self.assertEqual(november['summary']['samples'], 0)
        self.assertEqual(november['summary']['missing_expected_samples'], 8640)
        self.assertNotIn('2026-09', str(list((self.root / 'reports').iterdir())))

    def test_repeat_is_byte_and_mtime_stable_private_and_repairs_missing_pair(self):
        observer.archive(self.db, sample(stamp('2026-10')))
        review.generate(self.root, stamp('2026-11'))
        target = self.root / 'reports/2026-10.json'
        original = (target.read_bytes(), target.stat().st_mtime_ns)
        review.generate(self.root, stamp('2026-12'))
        self.assertEqual(original, (target.read_bytes(), target.stat().st_mtime_ns))
        self.assertEqual(target.stat().st_mode & 0o777, 0o600)
        self.assertEqual(target.parent.stat().st_mode & 0o777, 0o700)
        markdown = target.with_suffix('.md')
        markdown.unlink()
        review.generate(self.root, stamp('2026-12'))
        self.assertTrue(markdown.exists())

    def test_unknown_and_polling_gaps_break_failure_runs(self):
        begin = stamp('2026-10')
        for offset, result in [(0, 'failure'), (300, 'failure'), (600, 'unknown'), (900, 'failure'), (1800, 'failure')]:
            observer.archive(self.db, sample(begin + offset, result))
        report = review.make_report(self.db, '2026-10', stamp('2026-11'))
        self.assertEqual(report['failure_episodes']['ssh'], 3)
        self.assertEqual(report['summary']['checks']['ssh'], {'success': 0, 'failure': 4, 'unknown': 1})
        self.assertEqual(len(report['summary']['gaps']), 1)
        self.assertEqual(report['summary']['node_policy']['affected_nodes'], ['hive-as47'])
        self.assertEqual(report['summary']['latency_seconds']['ssh']['p95_nearest_rank'], 2)
        self.assertTrue(any('coverage' in item.lower() for item in report['recommendations']))

    def test_zero_and_negative_quota_growth_remain_exact(self):
        for final, growth in [(100, 0), (0, -100)]:
            with self.subTest(final=final):
                self.db.execute('DELETE FROM samples')
                self.db.execute('DELETE FROM incidents')
                self.db.commit()
                observer.archive(self.db, sample(stamp('2026-10'), used=100))
                observer.archive(self.db, sample(stamp('2026-10') + 300, used=final))
                report = review.make_report(self.db, '2026-10', stamp('2026-11'))
                capacity = report['summary']['capacity']['quota_used_bytes']
                self.assertEqual(capacity['growth'], growth)
                self.assertEqual(capacity['last'], final)
                self.assertFalse(any('forecast' in item.lower() for item in report['recommendations']))

    def test_partial_report_is_explicit_and_excludes_future_samples(self):
        begin = stamp('2026-10')
        observer.archive(self.db, sample(begin))
        observer.archive(self.db, sample(begin + 900, result='failure'))
        report = review.make_report(self.db, '2026-10', begin + 600)
        self.assertFalse(report['complete_month'])
        self.assertEqual(report['summary']['samples'], 1)
        self.assertEqual(report['summary']['end'], begin + 600)
        self.assertIn('PARTIAL', review.markdown(report))
        review.generate(self.root, begin + 600, include_partial=True)
        self.assertTrue((self.root / 'reports/2026-10-partial.md').exists())
        self.assertFalse((self.root / 'reports/2026-10.md').exists())

    def test_new_year_catchup(self):
        observer.archive(self.db, sample(stamp('2026-12')))
        self.assertEqual(review.generate(self.root, stamp('2027-01')), ['2026-12'])


if __name__ == '__main__':
    unittest.main()
