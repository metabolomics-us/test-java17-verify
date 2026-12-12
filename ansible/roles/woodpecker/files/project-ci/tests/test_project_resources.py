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

    # --- parallel agents per project -------------------------------------
    def plan(self, pending, running=(), jobs='', agents=None, projects=None, max_projects=None):
        data = copy.deepcopy(self.policy)
        if agents is not None:
            data['max_agents_per_project'] = agents
        if projects is not None:
            data['projects'] = projects
        if max_projects is not None:
            data['max_projects'] = max_projects
        queue = {'pending': [self.task(r, 100 + i) for i, r in enumerate(pending)],
                 'running': [self.task(r) for r in running]}
        result = self.dispatch.plan_projects(self.dispatch.parse_policy(data), queue, self.dispatch.parse_jobs(jobs))
        return [p for p, _ in result]

    def test_pending_workflows_each_get_an_allocation_up_to_the_cap(self):
        for count, expected in [(1, 1), (2, 2), (3, 3), (5, 3)]:
            with self.subTest(pending=count):
                self.assertEqual(self.plan(['org/repo'] * count, agents=3), ['org/repo'] * expected)

    def submit(self, pending, running=(), jobs='', agents=None, max_projects=None, refused=()):
        """What main() submits: the uncapped plan walked through the project gate.

        `refused` names projects whose sbatch is refused for resources (they use no slot).
        Uses the dispatcher's own functions; nothing is mocked.
        """
        data = copy.deepcopy(self.policy)
        if agents is not None:
            data['max_agents_per_project'] = agents
        if max_projects is not None:
            data['max_projects'] = max_projects
        policy = self.dispatch.parse_policy(data)
        queue = {'pending': [self.task(r, 100 + i) for i, r in enumerate(pending)],
                 'running': [self.task(r) for r in running]}
        parsed = self.dispatch.parse_jobs(jobs)
        gate = self.dispatch.project_gate(policy, queue, parsed)
        done = []
        for project, _ in self.dispatch.plan_projects(policy, queue, parsed, respect_capacity=False):
            if not gate.admit(project):
                continue
            if project in refused:
                continue
            gate.started(project)
            done.append(project)
        return done

    def test_main_never_starts_a_project_beyond_max_projects(self):
        # Review scenario 2: max_projects=1, agents=2, pending a, b, a: both of a's agents, never b.
        self.assertEqual(self.submit(['org/a', 'org/b', 'org/a'], agents=2, max_projects=1), ['org/a', 'org/a'])

    def test_occupied_project_grows_even_when_a_newer_project_is_older_in_the_queue(self):
        # Review scenario 3: a holds an allocation and runs; b is older but max_projects=1 is used up.
        self.assertEqual(self.submit(['org/b', 'org/a'], running=['org/a'], jobs='1|RUNNING|wpci-project:org/a',
                                     agents=2, max_projects=1), ['org/a'])

    def test_no_third_project_when_two_are_occupied(self):
        # Review scenario 1: a and z each hold one running allocation, max_projects=2.
        jobs = '1|RUNNING|wpci-project:org/a\n2|RUNNING|wpci-project:org/z'
        self.assertEqual(self.submit(['org/c', 'org/a'], running=['org/a', 'org/z'], jobs=jobs,
                                     agents=2, max_projects=2), ['org/a'])

    def test_main_matches_the_capped_plan_when_nothing_is_refused(self):
        cases = [(['org/a', 'org/b', 'org/a', 'org/c', 'org/b'], 3, 2),
                 (['org/x'] * 5 + ['org/y'] * 2, 2, 5),
                 (['org/a', 'org/b', 'org/c'], 1, 1)]
        for pending, agents, max_projects in cases:
            with self.subTest(pending=pending):
                self.assertEqual(self.submit(pending, agents=agents, max_projects=max_projects),
                                 self.plan(pending, agents=agents, max_projects=max_projects))

    def test_a_refused_project_frees_its_slot_for_the_next_project(self):
        self.assertEqual(self.submit(['org/a', 'org/b', 'org/c'], agents=1, max_projects=1, refused={'org/a'}),
                         ['org/b'])

    def test_missing_key_means_one_agent_per_project(self):
        self.assertNotIn('max_agents_per_project', self.policy)
        policy = self.dispatch.parse_policy(self.policy)
        self.assertEqual(policy.max_agents_per_project, 1)
        self.assertEqual(self.plan(['org/repo'] * 4), ['org/repo'])

    def test_allocations_at_cap_submit_nothing_and_below_cap_submit_the_rest(self):
        jobs = '1|RUNNING|wpci-project:org/repo\n2|RUNNING|wpci-project:org/repo\n3|PENDING|wpci-project:org/repo\n'
        self.assertEqual(self.plan(['org/repo'] * 5, running=['org/repo'] * 2, jobs=jobs, agents=3), [])
        jobs = '1|RUNNING|wpci-project:org/repo\n'
        self.assertEqual(self.plan(['org/repo'] * 5, running=['org/repo'], jobs=jobs, agents=3), ['org/repo'] * 2)
        self.assertEqual(self.plan(['org/repo'] * 5, running=['org/repo'], jobs=jobs, agents=1), [])

    def test_agar_case_one_running_three_pending(self):
        jobs = '1|RUNNING|wpci-project:berlinguyinca/agar\n'
        self.assertEqual(self.plan(['berlinguyinca/agar'] * 3, running=['berlinguyinca/agar'], jobs=jobs, agents=3),
                         ['berlinguyinca/agar'] * 2)

    def test_allocation_not_yet_running_covers_a_pending_workflow(self):
        jobs = '1|PENDING|wpci-project:org/repo\n'
        self.assertEqual(self.plan(['org/repo'], jobs=jobs, agents=3), [])
        self.assertEqual(self.plan(['org/repo'] * 3, jobs=jobs, agents=3), ['org/repo'] * 2)

    def test_untracked_running_workflows_count_against_the_cap(self):
        self.assertEqual(self.plan(['org/repo'] * 5, running=['org/repo'] * 2, agents=3), ['org/repo'])
        self.assertEqual(self.plan(['org/repo'] * 5, running=['org/repo'] * 3, agents=3), [])
        # one tracked allocation running one workflow is not counted twice
        self.assertEqual(self.plan(['org/repo'] * 5, running=['org/repo'],
                                   jobs='1|RUNNING|wpci-project:org/repo\n', agents=3), ['org/repo'] * 2)

    def test_per_project_override_beats_the_global_value(self):
        projects = {'org/big': {'cpus': 8, 'memory_mib': 16384, 'max_agents_per_project': 2}}
        got = self.plan(['org/big'] * 4 + ['org/small'] * 4, agents=3, projects=projects, max_projects=5)
        self.assertEqual(sorted(got), ['org/big'] * 2 + ['org/small'] * 3)
        policy = self.dispatch.parse_policy(dict(self.policy, projects=projects))
        self.assertEqual(policy.for_project('org/big'), (8, 16384))
        self.assertEqual(policy.agents_for_project('ORG/Big'), 2)
        self.assertEqual(policy.agents_for_project('org/other'), 1)

    def test_every_allocation_of_a_project_gets_the_project_budget(self):
        data = dict(self.policy, max_agents_per_project=2)
        plan = self.dispatch.plan_projects(self.dispatch.parse_policy(data),
                {'pending': [self.task('metabolomics-us/RTQC_v1')] * 2, 'running': []}, {})
        self.assertEqual(plan, [('metabolomics-us/RTQC_v1', (8, 16384))] * 2)

    def test_max_projects_caps_distinct_projects_not_agents(self):
        pending = ['org/a', 'org/a', 'org/b', 'org/b', 'org/c']
        # two project slots: a and b get both agents, c waits (oldest first)
        self.assertEqual(self.plan(pending, agents=2, max_projects=2), ['org/a', 'org/a', 'org/b', 'org/b'])
        # a project that already holds an allocation may grow even when slots are full
        jobs = '1|RUNNING|wpci-project:org/a\n2|RUNNING|wpci-project:org/z\n'
        self.assertEqual(self.plan(pending, running=['org/a', 'org/z'], jobs=jobs, agents=2, max_projects=2), ['org/a'])

    def test_oldest_first_across_projects_with_repeats(self):
        self.assertEqual(self.plan(['org/a', 'org/b', 'org/a'], agents=3, max_projects=5), ['org/a', 'org/b', 'org/a'])

    def test_invalid_max_agents_per_project_is_rejected(self):
        for bad in [0, -1, 101, True, '3', 2.0, None]:
            with self.subTest(top=bad), self.assertRaises(ValueError):
                self.dispatch.parse_policy(dict(self.policy, max_agents_per_project=bad))
            with self.subTest(project=bad), self.assertRaises(ValueError):
                self.dispatch.parse_policy(dict(self.policy, projects={
                    'org/x': {'cpus': 4, 'memory_mib': 8192, 'max_agents_per_project': bad}}))
        with self.assertRaises(ValueError):  # unknown key in an override
            self.dispatch.parse_policy(dict(self.policy, projects={'org/x': {'cpus': 4, 'memory_mib': 8192, 'other': 1}}))
        with self.assertRaises(ValueError):  # defaults/maximum stay strict
            self.dispatch.parse_policy(dict(self.policy, defaults={'cpus': 4, 'memory_mib': 8192, 'max_agents_per_project': 2}))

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


class SizedWorkflowTests(unittest.TestCase):
    """Docker workflows that declare cpus/mem labels (e.g. mona: cpus=8, mem=16G) get an
    allocation of exactly that size whose agent advertises !cpus=/!mem=. Before this they
    were silently skipped and waited forever."""

    @classmethod
    def setUpClass(cls):
        cls.dispatch = load('wpci-project-dispatch')
        cls.agent = load('wpci-docker-agent')

    def policy(self, agents=3, max_projects=10):
        return self.dispatch.parse_policy({'defaults': {'cpus': 4, 'memory_mib': 8192},
                                           'maximum': {'cpus': 24, 'memory_mib': 55296},
                                           'projects': {}, 'max_projects': max_projects,
                                           'max_agents_per_project': agents})

    def task(self, repo, created=100, **labels):
        base = {'repo': repo, 'backend': 'docker'}
        base.update(labels)
        return {'labels': base, 'created': created}

    def queue(self, pending, running=()):
        return {'pending': [dict(t, created=100 + i) for i, t in enumerate(pending)], 'running': list(running)}

    def test_mona_manual_pipeline_is_dispatched_with_its_own_size(self):
        task = self.task('metabolomics-us/mona', cpus='8', mem='16G')
        task['labels'].update({'org-id': '3', 'woodpecker-ci.org/event': 'manual'})
        plan = self.dispatch.plan_projects(self.policy(), self.queue([task]), {})
        self.assertEqual(len(plan), 1)
        project, budget = plan[0]
        self.assertEqual(project, 'metabolomics-us/mona')
        self.assertEqual((budget.cpus, budget.memory_mib, budget.size), (8, 16384, '8/16G'))

    def test_incomplete_or_non_canonical_sizes_are_not_dispatched(self):
        for labels in ({'cpus': '8'}, {'mem': '16G'}, {'cpus': '8.0', 'mem': '16G'},
                       {'cpus': '8', 'mem': '16GB'}, {'cpus': '8', 'mem': '16384M'}, {'cpus': '0', 'mem': '1G'}):
            with self.subTest(labels=labels):
                self.assertEqual(self.dispatch.pending_projects(self.queue([self.task('o/r', **labels)])), [])

    def test_odd_cpu_request_allocates_whole_cores_but_keeps_label(self):
        budget = self.dispatch.sized_budget('3/5G')
        self.assertEqual((budget.cpus, budget.memory_mib, budget.label_cpus), (4, 5120, '3'))

    def test_size_over_operator_maximum_is_skipped_not_fatal(self):
        pending = [self.task('o/big', cpus='32', mem='16G'), self.task('o/ok')]
        self.assertEqual([p for p, _ in self.dispatch.plan_projects(self.policy(), self.queue(pending), {})], ['o/ok'])

    def test_unsized_idle_allocation_does_not_cover_a_sized_workflow(self):
        jobs = self.dispatch.parse_jobs('1|PENDING|wpci-project:o/r\n')
        plan = self.dispatch.plan_projects(self.policy(), self.queue([self.task('o/r', cpus='8', mem='16G')]), jobs)
        self.assertEqual([b.size for _, b in plan], ['8/16G'])

    def test_sized_idle_allocation_covers_same_size_only(self):
        jobs = self.dispatch.parse_jobs('1|PENDING|wpci-project:o/r@8/16G\n')
        self.assertEqual(jobs, {'o/r': ['1@8/16G']})
        same = self.queue([self.task('o/r', cpus='8', mem='16G')])
        self.assertEqual(self.dispatch.plan_projects(self.policy(), same, jobs), [])
        other = self.queue([self.task('o/r', cpus='4', mem='16G'), self.task('o/r')])
        self.assertEqual([getattr(b, 'size', '') for _, b in self.dispatch.plan_projects(self.policy(), other, jobs)],
                         ['4/16G', ''])

    def test_agent_cap_counts_all_sizes_of_a_project(self):
        jobs = self.dispatch.parse_jobs('1|RUNNING|wpci-project:o/r@8/16G\n2|RUNNING|wpci-project:o/r\n')
        running = [self.task('o/r', cpus='8', mem='16G'), self.task('o/r')]
        pending = [self.task('o/r', cpus='8', mem='16G'), self.task('o/r'), self.task('o/r', cpus='2', mem='4G')]
        plan = self.dispatch.plan_projects(self.policy(agents=3), self.queue(pending, running), jobs)
        self.assertEqual(len(plan), 1)

    def test_sized_allocation_occupies_a_project_slot(self):
        jobs = self.dispatch.parse_jobs('1|RUNNING|wpci-project:o/a@8/16G\n')
        plan = self.dispatch.plan_projects(self.policy(max_projects=1), self.queue([self.task('o/b')]), jobs)
        self.assertEqual(plan, [])

    def test_bad_sized_comment_is_rejected(self):
        for comment in ('wpci-project:o/r@8', 'wpci-project:o/r@8/16GB', 'wpci-project:o/r@x/1G'):
            with self.subTest(comment=comment), self.assertRaises(ValueError):
                self.dispatch.parse_jobs('1|RUNNING|' + comment + '\n')

    def test_submission_passes_size_to_launcher_and_comment(self):
        config = {'job_name': 'wpci-whiteale-project', 'partition': 'low', 'reservation': '',
                  'walltime': '04:00:00', 'state_dir': '/s', 'log_dir': '/l',
                  'cluster_file': '/c.env', 'launcher': '/agent', 'constraint': 'docker'}
        command = self.dispatch.submission('metabolomics-us/mona', self.dispatch.sized_budget('8/16G'), Path('/p'), config)
        self.assertIn('--cpus-per-task=8', command)
        self.assertIn('--mem=16384M', command)
        self.assertIn('--comment=wpci-project:metabolomics-us/mona@8/16G', command)
        export = [a for a in command if a.startswith('--export=')][0]
        self.assertTrue(export.endswith(',WPCI_SIZE_CPUS=8,WPCI_SIZE_MEM=16G'))
        # The comment the dispatcher writes is one parse_jobs reads back.
        jobs = self.dispatch.parse_jobs('5|RUNNING|' + command[command.index('--comment=wpci-project:metabolomics-us/mona@8/16G')][len('--comment='):] + '\n')
        self.assertEqual(jobs, {'metabolomics-us/mona': ['5@8/16G']})
        unsized = self.dispatch.submission('o/r', self.dispatch.Resources(4, 8192), Path('/p'), config)
        self.assertIn('--comment=wpci-project:o/r', unsized)
        self.assertNotIn('WPCI_SIZE', ' '.join(unsized))

    def test_launcher_advertises_required_size_labels(self):
        secrets = {'WOODPECKER_SERVER': 's', 'WOODPECKER_AGENT_SECRET': 'x'}
        env = self.agent.agent_environment({'PATH': '/bin', 'WPCI_SIZE_CPUS': '8', 'WPCI_SIZE_MEM': '16G'},
                                           secrets, 'n', Path('/run/d.sock'), project='metabolomics-us/mona')
        self.assertEqual(env['WOODPECKER_AGENT_LABELS'],
                         'platform=linux/amd64,cluster=hive,!backend=docker,!repo=metabolomics-us/mona,!cpus=8,!mem=16G')
        self.assertNotIn('WPCI_SIZE_CPUS', env)
        plain = self.agent.agent_environment({'PATH': '/bin'}, secrets, 'n', Path('/run/d.sock'), project='o/r')
        self.assertNotIn('cpus', plain['WOODPECKER_AGENT_LABELS'])
        for bad in ({'WPCI_SIZE_CPUS': '8'}, {'WPCI_SIZE_CPUS': '8', 'WPCI_SIZE_MEM': '16G,x=y'}):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                self.agent.agent_environment(dict(bad, PATH='/bin'), secrets, 'n', Path('/run/d.sock'), project='o/r')
