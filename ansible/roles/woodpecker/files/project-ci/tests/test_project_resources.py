"""Project budgets are pure policy; no scheduler or HTTP substitutes."""
import copy
import unittest
import importlib.machinery
import importlib.util
from pathlib import Path


def load(name):
    path = Path(__file__).resolve().parents[1] / name
    loader = importlib.machinery.SourceFileLoader(name, str(path))
    spec = importlib.util.spec_from_loader(name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


class ProjectResourcesTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.dispatch = load('wpci-project-dispatch')
        cls.agent = load('wpci-docker-agent')

    def setUp(self):
        self.policy = {'defaults': {'cpus': 4, 'memory_mib': 8192},
                       'maximum': {'cpus': 24, 'memory_mib': 55296},
                       'projects': {'metabolomics-us/RTQC_v1': {'cpus': 8, 'memory_mib': 16384}},
                       'max_projects': 2}

    def task(self, repo, created=100):
        return {'labels': {'repo': repo, 'backend': 'docker'}, 'created': created}

    def test_project_override_and_default_are_independent_of_workflow(self):
        policy = self.dispatch.parse_policy(self.policy)
        self.assertEqual(policy.for_project('metabolomics-us/rtqc_v1'), (8, 16384))
        self.assertEqual(policy.for_project('metabolomics-us/another'), (4, 8192))

    def test_invalid_and_over_limit_requests_fail_before_scheduling(self):
        for cpu, memory in [(0, 8192), (3, 8192), (True, 8192), (26, 8192),
                            (4, 0), (4, '8G'), (4, 56000), (4, True)]:
            data = copy.deepcopy(self.policy)
            data['defaults'] = {'cpus': cpu, 'memory_mib': memory}
            with self.subTest(cpu=cpu, memory=memory), self.assertRaises(ValueError):
                self.dispatch.parse_policy(data)
        for repo in ['*', 'org/repo,INJECT=yes', 'org/../repo']:
            data = copy.deepcopy(self.policy)
            data['projects'] = {repo: {'cpus': 4, 'memory_mib': 8192}}
            with self.assertRaises(ValueError):
                self.dispatch.parse_policy(data)

    def test_all_workflows_and_branches_of_a_project_share_one_slot(self):
        queue = {'pending': [self.task('org/repo'), self.task('org/repo'), self.task('org/other')],
                 'running': []}
        self.assertEqual(self.dispatch.pending_projects(queue), ['org/repo', 'org/other'])
        jobs = self.dispatch.parse_jobs('100|RUNNING|wpci-project:org/repo\n')
        plan = self.dispatch.plan_projects(self.dispatch.parse_policy(self.policy), queue, jobs)
        self.assertEqual([p for p, _ in plan], ['org/other'])

    def test_pending_completing_and_unknown_scheduler_states_keep_project_slot(self):
        queue = {'pending': [self.task('org/repo')], 'running': []}
        for state in ['PENDING', 'COMPLETING', 'REQUEUED', 'FUTURE_STATE']:
            jobs = self.dispatch.parse_jobs('100|' + state + '|wpci-project:org/repo\n')
            self.assertEqual(self.dispatch.plan_projects(self.dispatch.parse_policy(self.policy), queue, jobs), [])
        jobs = self.dispatch.parse_jobs('100|COMPLETED|wpci-project:org/repo\n')
        self.assertEqual(len(self.dispatch.plan_projects(self.dispatch.parse_policy(self.policy), queue, jobs)), 1)

    def test_legacy_workers_and_duplicate_project_allocations_block_rollout(self):
        for rows in ['100|RUNNING|wpci-docker:kvm-node-3\n',
                     '100|RUNNING|wpci-project:org/repo\n101|PENDING|wpci-project:org/repo\n',
                     'malformed']:
            with self.assertRaises(ValueError):
                self.dispatch.parse_jobs(rows)

    def test_paused_queue_wrong_backend_and_extra_constraints_do_not_launch_agents(self):
        self.assertEqual(self.dispatch.pending_projects({'paused': True, 'pending': [self.task('org/repo')], 'running': []}), [])
        for extra in [{'backend': 'local'}, {'platform': 'linux/arm64'}, {'cluster': 'whiteale'}, {'custom': 'unknown'}]:
            task = self.task('org/repo'); task['labels'].update(extra)
            self.assertEqual(self.dispatch.pending_projects({'pending': [task], 'running': []}), [])
        with self.assertRaises(ValueError):
            self.dispatch.pending_projects({'pending': 'invalid', 'running': []})

    def test_explicit_null_queue_buckets_are_empty_but_missing_or_inconsistent_is_invalid(self):
        self.assertEqual(self.dispatch.pending_projects({'pending': None, 'running': None}), [])
        self.assertEqual(self.dispatch.pending_projects({'pending': [self.task('org/repo')], 'running': None}), ['org/repo'])
        for queue in [{'pending': []}, {'pending': None, 'running': [], 'stats': {'pending_count': 1}},
                      {'pending': [], 'running': [], 'stats': {'running_count': 1}},
                      {'pending': [], 'running': [], 'stats': {'running_count': False}}]:
            with self.assertRaises(ValueError):
                self.dispatch.pending_projects(queue)

    def test_dot_prefixed_repository_is_valid_without_weakening_path_validation(self):
        self.assertEqual(self.dispatch.repository('org/.github'), 'org/.github')
        for value in ['org/.', 'org/..', 'org/repo,other=1', 'org/repo/child']:
            with self.assertRaises(ValueError):
                self.dispatch.repository(value)

    def test_only_definitive_scheduler_refusals_clear_uncertainty(self):
        self.assertTrue(self.dispatch.definitive_refusal('sbatch: error: Batch job submission failed: Invalid partition name specified'))
        self.assertFalse(self.dispatch.definitive_refusal('sbatch: error: Batch job submission failed: Socket timed out'))
        self.assertFalse(self.dispatch.definitive_refusal('unrecognized error'))

    def test_server_metadata_does_not_block_normal_docker_workflows(self):
        task = self.task('org/repo')
        task['labels'].update({'org-id': '1', 'woodpecker-ci.org/branch': 'main',
                               'woodpecker-ci.org/repo-full-name': 'org/repo',
                               'woodpecker-ci.org/event': 'pull_request'})
        self.assertEqual(self.dispatch.pending_projects({'pending': [task], 'running': []}), ['org/repo'])

    def test_global_capacity_and_oldest_first_fairness(self):
        queue = {'pending': [self.task('org/new', 200), self.task('org/old', 10), self.task('org/middle', 100)], 'running': []}
        jobs = self.dispatch.parse_jobs('9|RUNNING|wpci-project:org/busy\n')
        plan = self.dispatch.plan_projects(self.dispatch.parse_policy(self.policy), queue, jobs)
        self.assertEqual([p for p, _ in plan], ['org/old'])
        candidates = self.dispatch.plan_projects(self.dispatch.parse_policy(self.policy), queue, jobs, respect_capacity=False)
        self.assertEqual([p for p, _ in candidates], ['org/old', 'org/middle', 'org/new'])

    def test_running_work_on_an_untracked_agent_does_not_duplicate_project(self):
        queue = {'pending': [self.task('org/repo')], 'running': [self.task('org/repo')]}
        self.assertEqual(self.dispatch.plan_projects(self.dispatch.parse_policy(self.policy), queue, {}), [])

    def test_bootstrap_archive_requires_an_absolute_path_and_checksum(self):
        self.assertIsNone(self.agent.bootstrap_spec({}))
        good = {'WPCI_DOCKER_BOOTSTRAP_ARCHIVE': '/shared/bootstrap.tar',
                'WPCI_DOCKER_BOOTSTRAP_SHA256': 'a' * 64}
        self.assertEqual(self.agent.bootstrap_spec(good), ('/shared/bootstrap.tar', 'a' * 64))
        for data in [{'WPCI_DOCKER_BOOTSTRAP_ARCHIVE': '/shared/bootstrap.tar'},
                     dict(good, WPCI_DOCKER_BOOTSTRAP_ARCHIVE='relative.tar'),
                     dict(good, WPCI_DOCKER_BOOTSTRAP_SHA256='invalid')]:
            with self.assertRaises(ValueError):
                self.agent.bootstrap_spec(data)

    def test_bootstrap_archive_rejects_worker_owned_files_before_docker(self):
        import os, tempfile
        from pathlib import Path
        if os.getuid() == 0:
            self.skipTest('This boundary test requires an unprivileged process')
        with tempfile.TemporaryDirectory() as tmp:
            archive = Path(tmp) / 'untrusted.tar'
            archive.write_bytes(b'not an image archive')
            with self.assertRaises(ValueError):
                self.agent.preload_images(['docker'], {}, str(archive), 'a' * 64)

    def test_project_agent_matches_only_its_project_and_exits_after_workflow(self):
        env = self.agent.agent_environment({'PATH': '/bin'},
                {'WOODPECKER_SERVER': 'ci.example:443', 'WOODPECKER_AGENT_SECRET': 'unused-test-value'},
                'whiteale-docker-99', '/private/docker.sock', project='org/repo')
        self.assertIn('!repo=org/repo', env['WOODPECKER_AGENT_LABELS'])
        self.assertEqual(env['WOODPECKER_AGENT_SINGLE_WORKFLOW'], 'true')
        self.assertEqual(env['WOODPECKER_MAX_WORKFLOWS'], '1')

class ProjectConfigurationIntegrationTests(unittest.TestCase):
    def test_real_cli_validates_policy_without_queue_or_scheduler_access(self):
        import json
        import subprocess
        import tempfile
        from pathlib import Path
        program = Path(__file__).resolve().parents[1] / 'wpci-project-dispatch'
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            config = {'policy': {'defaults': {'cpus': 4, 'memory_mib': 8192},
                                 'maximum': {'cpus': 24, 'memory_mib': 55296},
                                 'projects': {}, 'max_projects': 2},
                      'job_name': 'wpci-whiteale-project', 'partition': 'compute',
                      'reservation': 'whiteale-ci-share', 'walltime': '04:00:00',
                      'state_dir': str(root / 'state'), 'log_dir': str(root / 'logs'), 'cluster_file': str(root / 'cluster.env'),
                      'launcher': str(root / 'agent'), 'dispatch_env': str(root / 'absent-credentials')}
            path = root / 'config.json'
            path.write_text(json.dumps(config))
            result = subprocess.run([str(program), '--validate-config', str(path)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse((root / 'state').exists())
            config['policy']['defaults']['memory_mib'] = 999999
            path.write_text(json.dumps(config))
            result = subprocess.run([str(program), '--validate-config', str(path)], capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse((root / 'state').exists())

    def test_submission_pins_project_and_requested_budget_without_shell(self):
        dispatch = load('wpci-project-dispatch')
        from pathlib import Path
        config = {'job_name': 'wpci-whiteale-project', 'partition': 'compute',
                  'reservation': 'whiteale-ci-share', 'walltime': '04:00:00',
                  'state_dir': '/controller/state', 'log_dir': '/shared/logs', 'cluster_file': '/shared/cluster.env',
                  'launcher': '/shared/agent'}
        command = dispatch.submission('owner/repository', dispatch.Resources(8, 16384), Path('/policy.json'), config)
        self.assertIn('--cpus-per-task=8', command)
        self.assertIn('--mem=16384M', command)
        self.assertIn('--comment=wpci-project:owner/repository', command)
        self.assertIn('--no-requeue', command)
        self.assertIn('--export=ALL,WPCI_CLUSTER_FILE=/shared/cluster.env,WPCI_DOCKER_PROJECT=owner/repository', command)
        self.assertEqual(command[-1], '/shared/agent')
        config.update(bootstrap_archive='/shared/bootstrap.tar', bootstrap_sha256='a' * 64)
        command = dispatch.submission('owner/repository', dispatch.Resources(8, 16384), Path('/policy.json'), config)
        export = next(arg for arg in command if arg.startswith('--export='))
        self.assertIn(',WPCI_DOCKER_BOOTSTRAP_ARCHIVE=/shared/bootstrap.tar', export)
        self.assertIn(',WPCI_DOCKER_BOOTSTRAP_SHA256=' + 'a' * 64, export)
        config['bootstrap_sha256'] = 'invalid'
        with self.assertRaises(ValueError):
            dispatch.submission('owner/repository', dispatch.Resources(8, 16384), Path('/policy.json'), config)


class DockerConstraintTests(unittest.TestCase):
    """Docker CI only works on nodes with the `docker` Slurm feature (kvm-node-[1,3])."""

    def config(self, **extra):
        base = {'job_name': 'wpci-whiteale-project', 'partition': 'low', 'reservation': '',
                'walltime': '04:00:00', 'state_dir': '/controller/state', 'log_dir': '/shared/logs',
                'cluster_file': '/shared/cluster.env', 'launcher': '/shared/agent'}
        base.update(extra)
        return base

    def test_constraint_is_requested(self):
        dispatch = load('wpci-project-dispatch')
        from pathlib import Path
        command = dispatch.submission('o/r', dispatch.Resources(4, 8192), Path('/p'), self.config(constraint='docker'))
        self.assertIn('--constraint=docker', command)
        self.assertIn('--partition=low', command)
        self.assertEqual(command[-1], '/shared/agent')

    def test_empty_or_missing_constraint_adds_no_flag(self):
        dispatch = load('wpci-project-dispatch')
        from pathlib import Path
        for config in (self.config(constraint=''), self.config()):
            command = dispatch.submission('o/r', dispatch.Resources(4, 8192), Path('/p'), config)
            self.assertFalse(any(arg.startswith('--constraint') for arg in command))

    def test_constraint_cannot_inject_arguments(self):
        dispatch = load('wpci-project-dispatch')
        from pathlib import Path
        for bad in ('docker --wrap=id', 'docker,--x', '-x', 'docker&gpu'):
            with self.assertRaises(ValueError):
                dispatch.submission('o/r', dispatch.Resources(4, 8192), Path('/p'), self.config(constraint=bad))


class ReservationOptionalTests(unittest.TestCase):
    """Drives the real wpci-project-dispatch main() with real subprocess calls.
    Slurm is not installed on dev/CI hosts, so scontrol, squeue and sbatch are
    small shell executables on 'slurm_bin' (first on PATH) that mimic Slurm's
    exit codes and output; sbatch records its argv. Only fetch_queue (HTTPS to
    Woodpecker) is replaced in-process with a one-project queue."""

    def run_dispatch(self, reservation, existing, scontrol_rc=None):
        import json, os, stat, subprocess, tempfile
        program = Path(__file__).resolve().parents[1] / 'wpci-project-dispatch'
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bindir = root / 'bin'
            bindir.mkdir()
            def exe(name, body):
                f = bindir / name
                f.write_text('#!/bin/sh\n' + body)
                f.chmod(f.stat().st_mode | stat.S_IEXEC)
            # scontrol mimics Slurm: rc 0 + ReservationName= when present;
            # rc 1 + "Reservation X not found" when absent.
            if scontrol_rc is not None:
                exe('scontrol', 'echo "slurm_load_resv: Unable to contact slurm controller" >&2; exit 1\n')
            elif existing:
                exe('scontrol', 'echo "ReservationName=$3 StartTime=2026-01-01T00:00:00"\n')
            else:
                exe('scontrol', 'echo "Reservation $3 not found" >&2; exit 1\n')
            exe('squeue', 'exit 0\n')
            exe('sbatch', 'echo "$@" > "%s/sbatch.args"; echo 42\n' % root)
            dispatch = load('wpci-project-dispatch')
            dispatch.fetch_queue = lambda _path: {'paused': False, 'stats': {'pending_count': 1, 'running_count': 0},
                'pending': [{'labels': {'backend': 'docker', 'repo': 'o/r'}, 'created': 1}], 'running': []}
            config = {'policy': {'defaults': {'cpus': 4, 'memory_mib': 8192},
                                 'maximum': {'cpus': 24, 'memory_mib': 55296},
                                 'projects': {}, 'max_projects': 2},
                      'job_name': 'wpci-whiteale-project', 'partition': 'low', 'reservation': reservation,
                      'walltime': '04:00:00', 'state_dir': str(root / 'state'), 'log_dir': str(root / 'logs'),
                      'cluster_file': str(root / 'cluster.env'), 'launcher': str(root / 'agent'),
                      'dispatch_env': str(root / 'unused'), 'slurm_bin': str(bindir)}
            path = root / 'config.json'
            path.write_text(json.dumps(config))
            import io, sys, contextlib
            out = io.StringIO()
            old_argv, old_path = sys.argv, os.environ['PATH']
            sys.argv = ['wpci-project-dispatch', str(path)]
            try:
                with contextlib.redirect_stdout(out):
                    try:
                        code = dispatch.main()
                    except RuntimeError:
                        code = 'error'
            finally:
                sys.argv, os.environ['PATH'] = old_argv, old_path
            args = (root / 'sbatch.args')
            return code, out.getvalue(), args.read_text() if args.exists() else None

    def test_existing_reservation_is_passed(self):
        code, out, args = self.run_dispatch('whiteale-ci-share', existing=True)
        self.assertEqual(code, 0)
        self.assertIn('--reservation=whiteale-ci-share', args)
        self.assertIn('--partition=low', args)
        self.assertNotIn('does not exist', out)

    def test_missing_reservation_is_dropped_and_logged_once(self):
        code, out, args = self.run_dispatch('whiteale-ci-share', existing=False)
        self.assertEqual(code, 0)
        self.assertNotIn('--reservation', args)
        self.assertEqual(out.count('does not exist; submitting without a reservation'), 1)

    def test_empty_reservation_never_asks_scontrol(self):
        code, out, args = self.run_dispatch('', existing=True, scontrol_rc=1)  # scontrol would fail if called
        self.assertEqual(code, 0)
        self.assertNotIn('--reservation', args)
        self.assertNotIn('does not exist', out)

    def test_unclear_scontrol_answer_submits_nothing(self):
        code, out, args = self.run_dispatch('whiteale-ci-share', existing=True, scontrol_rc=1)
        self.assertEqual(code, 'error')
        self.assertIsNone(args)

    def test_empty_reservation_validates(self):
        dispatch = load('wpci-project-dispatch')
        config = {'job_name': 'j', 'partition': 'low', 'reservation': '', 'walltime': '04:00:00',
                  'state_dir': '/s', 'log_dir': '/l', 'cluster_file': '/c', 'launcher': '/a'}
        self.assertNotIn('--reservation', ' '.join(dispatch.submission('o/r', dispatch.Resources(4, 1), Path('/p'), config)))


if __name__ == '__main__':
    unittest.main()
