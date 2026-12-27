#!/usr/bin/env python3

from __future__ import annotations

import datetime as dt
import fcntl
import importlib.machinery
import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
import uuid
from pathlib import Path
from unittest import mock


SCRIPT = Path(__file__).with_name("houkago-ops-reconcile-worker")
LOADER = importlib.machinery.SourceFileLoader("houkago_ops_reconcile_worker", str(SCRIPT))
SPEC = importlib.util.spec_from_loader(LOADER.name, LOADER)
MODULE = importlib.util.module_from_spec(SPEC)
sys.modules[LOADER.name] = MODULE
LOADER.exec_module(MODULE)


def git(repository: Path, *arguments: str) -> str:
    result = subprocess.run(
        ["git", "-C", str(repository), *arguments],
        check=True,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True)
    return result.stdout.strip()


class FixtureWorker(MODULE.OpsReconcileWorker):
    def __init__(self, config):
        super().__init__(config)
        self.runtime_actions = []
        self.fail_validation = False
        self.fail_after_install = False
        self.interrupt_after_install = False

    def validate_staged(self, staged):
        if self.fail_validation:
            raise MODULE.ReconcileError("synthetic_validation_failure")
        if "compose.prod.yml" not in staged:
            raise MODULE.ReconcileError("missing_managed_compose")

    def validate_live(self, staged, changed=None):
        for item in self.config.managed_files():
            source = staged.get(item.source)
            if source is None:
                continue
            if MODULE.sha256_file(source) != MODULE.sha256_file(item.target):
                raise MODULE.ReconcileError("managed_install_mismatch")

    def apply_runtime_actions(self, changed):
        self.runtime_actions.append(tuple(item.source for item in changed))

    def install_changed(self, changed, staged):
        super().install_changed(changed, staged)
        if self.interrupt_after_install:
            raise MODULE.WorkerInterrupted("synthetic_interrupt")
        if self.fail_after_install:
            raise MODULE.ReconcileError("synthetic_install_failure")


class ValidationScopeWorker(MODULE.OpsReconcileWorker):
    def __init__(self, config):
        super().__init__(config)
        self.commands = []

    def validate_staged(self, staged):
        pass

    def run_command(self, arguments, **kwargs):
        self.commands.append(arguments)


class OpsReconcileWorkerTest(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="houkago-ops-worker-test-")
        self.root = Path(self.temporary.name)
        self.source = self.root / "source"
        self.remote = self.root / "remote.git"
        self.server = self.root / "server"
        self.install_root = self.root / "installed"
        self.spool = self.root / "spool"
        self.state = self.root / "state"
        self.backups = self.root / "backups"
        self.locks = self.root / "locks"
        for path in (self.source, self.spool, self.state, self.backups, self.locks):
            path.mkdir(parents=True)
        self.state.chmod(0o700)
        for name in (".tmp", "incoming", "processing", "succeeded", "failed"):
            (self.spool / name).mkdir()
        (self.locks / "backend-maintenance.lock").touch()
        self.server_env = self.root / "server.env"
        self.release_env = self.root / "release.env"
        self.server_env.write_text("SYNTHETIC=true\n", encoding="utf-8")

        git(self.source, "init", "-b", "main")
        git(self.source, "config", "user.name", "Ops Worker Test")
        git(self.source, "config", "user.email", "ops-worker@example.invalid")
        self.config = MODULE.Config(
            spool_root=self.spool,
            state_root=self.state,
            backup_root=self.backups,
            server_root=self.server,
            server_git_user="",
            server_env=self.server_env,
            release_env=self.release_env,
            compose_project_name="server",
            maintenance_lock=self.locks / "backend-maintenance.lock",
            maintenance_lock_timeout=1,
            install_root=self.install_root)
        self.seed_managed_files("old")
        classifier_source = SCRIPT.parent.parent / "ci" / "classify_backend_changes.py"
        classifier_target = self.source / "ops/ci/classify_backend_changes.py"
        classifier_target.parent.mkdir(parents=True, exist_ok=True)
        classifier_target.write_bytes(classifier_source.read_bytes())
        git(self.source, "add", ".")
        git(self.source, "commit", "-m", "old ops")
        self.old_revision = git(self.source, "rev-parse", "HEAD")
        self.write_app_release(self.old_revision)
        git(self.source, "init", "--bare", str(self.remote))
        git(self.source, "remote", "add", "origin", str(self.remote))
        git(self.source, "push", "-u", "origin", "main")

        changed = self.source / "ops/systemd/houkago-ops-reconcile.service"
        changed.write_text("new ops service\n", encoding="utf-8")
        worker = self.source / "ops/ops-reconcile/houkago-ops-reconcile-worker"
        worker.write_text("#!/usr/bin/env python3\n# self update\n", encoding="utf-8")
        git(self.source, "add", ".")
        git(self.source, "commit", "-m", "new ops")
        self.new_revision = git(self.source, "rev-parse", "HEAD")
        git(self.source, "push", "origin", "main")

        git(self.root, "init", "-b", "main", str(self.server))
        git(self.server, "remote", "add", "origin", str(self.remote))
        git(self.server, "fetch", "origin", "main")
        git(self.server, "checkout", "-B", "main", self.old_revision)

        self.worker = FixtureWorker(self.config)
        self.worker.ensure_directories()
        self.install_revision(self.old_revision)
        with tempfile.TemporaryDirectory(dir=self.worker.temporary) as directory:
            staged = self.worker.stage_revision(self.old_revision, Path(directory))
            MODULE.atomic_json(
                self.worker.current_state_path,
                self.worker.build_state(self.old_revision, staged),
                0o600)

    def tearDown(self):
        self.temporary.cleanup()

    def seed_managed_files(self, marker: str):
        config = MODULE.Config(
            spool_root=Path("/tmp/unused"),
            state_root=Path("/tmp/unused"),
            backup_root=Path("/tmp/unused"),
            server_root=Path("/tmp/unused"),
            server_git_user="",
            server_env=Path("/tmp/unused"),
            release_env=Path("/tmp/unused"),
            compose_project_name="server",
            maintenance_lock=Path("/tmp/unused"),
            maintenance_lock_timeout=1,
            install_root=Path("/"))
        for item in config.managed_files():
            path = self.source / item.source
            path.parent.mkdir(parents=True, exist_ok=True)
            if item.source.endswith("ops-reconcile-worker"):
                content = "#!/usr/bin/env python3\n"
            elif item.kind == "worker":
                content = "#!/usr/bin/env bash\nset -eu\n"
            elif item.source == "compose.prod.yml":
                content = "services: {}\n"
            else:
                content = f"{marker} {item.source}\n"
            path.write_text(content, encoding="utf-8")

    def install_revision(self, revision: str):
        with tempfile.TemporaryDirectory(dir=self.worker.temporary) as directory:
            staged = self.worker.stage_revision(revision, Path(directory))
            for item in self.config.managed_files():
                if item.source in staged:
                    MODULE.atomic_install(staged[item.source], item.target, item.mode)

    def write_job(self, directory: Path, revision: str | None = None) -> tuple[str, Path]:
        delivery_id = str(uuid.uuid4())
        now = dt.datetime.now(dt.timezone.utc) - dt.timedelta(seconds=10)
        job = {
            "deliveryId": delivery_id,
            "revision": revision or self.new_revision,
            "receivedAt": now.isoformat().replace("+00:00", "Z"),
            "notBefore": (now + dt.timedelta(seconds=5)).isoformat().replace("+00:00", "Z"),
        }
        path = directory / f"{delivery_id}.json"
        path.write_text(json.dumps(job), encoding="utf-8")
        return delivery_id, path

    def current_revision(self) -> str:
        return self.worker.load_state(self.worker.current_state_path)["revision"]

    def write_app_release(self, revision: str) -> None:
        self.release_env.write_text(
            "HOUKAGO_SERVER_IMAGE=ghcr.io/hokago-memories/houkago.server@sha256:"
            + "a" * 64
            + f"\nHOUKAGO_SERVER_REVISION={revision}\n"
            + "HOUKAGO_SERVER_SCHEMA_COMPATIBILITY=unchanged\n",
            encoding="utf-8")

    def commit_files(self, message: str, files: dict[str, str]) -> str:
        for relative_path, content in files.items():
            path = self.source / relative_path
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content, encoding="utf-8")
        git(self.source, "add", ".")
        git(self.source, "commit", "-m", message)
        revision = git(self.source, "rev-parse", "HEAD")
        git(self.source, "push", "origin", "main")
        return revision

    def test_compose_validation_does_not_inherit_host_spool_paths(self):
        worker = MODULE.OpsReconcileWorker(self.config)
        overrides = {"HOUKAGO_DEPLOY_SPOOL_ROOT": "/host/jobs", "HOUKAGO_OPS_SPOOL_ROOT": "/host/jobs/ops"}
        with mock.patch.dict(os.environ, overrides), mock.patch.object(worker, "run_command") as run:
            worker.validate_staged({"compose.prod.yml": self.source / "compose.prod.yml"})
            self.assertEqual(run.call_args.args[0][:2], ["docker", "compose"])
            self.assertTrue(overrides.keys().isdisjoint(run.call_args.kwargs["environment"]))

    def test_success_installs_only_changed_allowlist_and_updates_separate_state(self):
        delivery_id, _ = self.write_job(self.worker.incoming)

        self.assertEqual(0, self.worker.run())

        self.assertTrue((self.worker.succeeded / f"{delivery_id}.json").is_file())
        self.assertEqual(self.new_revision, self.current_revision())
        self.assertEqual(
            self.old_revision,
            self.worker.load_state(self.worker.previous_state_path)["revision"])
        self.assertEqual(self.new_revision, git(self.server, "rev-parse", "HEAD"))
        self.assertIn(
            "new ops service",
            self.config.installed("/etc/systemd/system/houkago-ops-reconcile.service").read_text())
        self.assertIn(
            "self update",
            self.config.installed("/usr/local/sbin/houkago-ops-reconcile-worker").read_text())
        changed = set(self.worker.runtime_actions[-1])
        self.assertEqual({
            "ops/systemd/houkago-ops-reconcile.service",
            "ops/ops-reconcile/houkago-ops-reconcile-worker",
        }, changed)

    def test_historical_control_and_deployed_app_allow_managed_ops_install(self):
        self.commit_files(
            "control plane",
            {".github/workflows/policy.yml": "name: policy\n"})
        app_revision = self.commit_files(
            "application",
            {"src/main/java/example/App.java": "class App {}\n"})
        target_revision = self.commit_files(
            "operations follow-up",
            {"ops/systemd/houkago-ops-reconcile.service": "staged ops service\n"})
        self.write_app_release(app_revision)
        delivery_id, _ = self.write_job(self.worker.incoming, target_revision)

        self.assertEqual(0, self.worker.run())

        self.assertTrue((self.worker.succeeded / f"{delivery_id}.json").is_file())
        self.assertEqual(target_revision, self.current_revision())
        self.assertIn(
            "staged ops service",
            self.config.installed(
                "/etc/systemd/system/houkago-ops-reconcile.service").read_text())
        self.assertFalse(self.config.installed("/.github/workflows/policy.yml").exists())
        self.assertFalse(self.config.installed("/src/main/java/example/App.java").exists())

    def test_cumulative_mixed_app_change_blocks_before_live_mutation(self):
        self.commit_files(
            "mixed",
            {
                "src/main/java/example/App.java": "class App {}\n",
                "ops/systemd/houkago-ops-reconcile.service": "mixed ops service\n",
            })
        target_revision = self.commit_files(
            "operations follow-up",
            {"ops/systemd/houkago-ops-reconcile.service": "follow-up ops service\n"})
        delivery_id, _ = self.write_job(self.worker.incoming, target_revision)
        target = self.config.installed("/etc/systemd/system/houkago-ops-reconcile.service")
        before = target.read_bytes()

        self.assertEqual(1, self.worker.run())

        self.assertTrue((self.worker.failed / f"{delivery_id}.json").is_file())
        self.assertEqual(before, target.read_bytes())
        self.assertEqual(self.old_revision, self.current_revision())
        self.assertEqual(self.old_revision, git(self.server, "rev-parse", "HEAD"))
        self.assertEqual([], list(self.backups.glob("*/manifest.json")))

    def test_current_taxonomy_unknown_blocks_before_live_mutation(self):
        self.commit_files(
            "unknown",
            {"unclassified/runtime.conf": "unknown\n"})
        target_revision = self.commit_files(
            "operations follow-up",
            {"ops/systemd/houkago-ops-reconcile.service": "unknown follow-up\n"})
        delivery_id, _ = self.write_job(self.worker.incoming, target_revision)
        before = self.config.installed(
            "/etc/systemd/system/houkago-ops-reconcile.service").read_bytes()

        self.assertEqual(1, self.worker.run())

        self.assertTrue((self.worker.failed / f"{delivery_id}.json").is_file())
        self.assertEqual(
            before,
            self.config.installed(
                "/etc/systemd/system/houkago-ops-reconcile.service").read_bytes())
        self.assertEqual(self.old_revision, self.current_revision())

    def test_cumulative_migration_blocks_ops_reconcile(self):
        self.commit_files(
            "migration",
            {"src/main/resources/db/migration/V99__fixture.sql": "select 1;\n"})
        target_revision = self.commit_files(
            "operations follow-up",
            {"ops/systemd/houkago-ops-reconcile.service": "migration follow-up\n"})
        delivery_id, _ = self.write_job(self.worker.incoming, target_revision)

        self.assertEqual(1, self.worker.run())

        self.assertTrue((self.worker.failed / f"{delivery_id}.json").is_file())
        self.assertEqual(self.old_revision, self.current_revision())
        self.assertEqual(self.old_revision, git(self.server, "rev-parse", "HEAD"))

    def test_invalid_app_release_state_blocks_ops_reconcile(self):
        target_revision = self.commit_files(
            "operations follow-up",
            {"ops/systemd/houkago-ops-reconcile.service": "invalid state follow-up\n"})
        self.release_env.write_text("invalid\n", encoding="utf-8")
        delivery_id, _ = self.write_job(self.worker.incoming, target_revision)

        self.assertEqual(1, self.worker.run())

        self.assertTrue((self.worker.failed / f"{delivery_id}.json").is_file())
        self.assertEqual(self.old_revision, self.current_revision())

    def test_missing_app_release_state_blocks_ops_reconcile(self):
        target_revision = self.commit_files(
            "operations follow-up",
            {"ops/systemd/houkago-ops-reconcile.service": "missing state follow-up\n"})
        self.release_env.unlink()
        delivery_id, _ = self.write_job(self.worker.incoming, target_revision)

        self.assertEqual(1, self.worker.run())

        self.assertTrue((self.worker.failed / f"{delivery_id}.json").is_file())
        self.assertEqual(self.old_revision, self.current_revision())

    def test_missing_app_revision_blocks_ops_reconcile(self):
        target_revision = self.commit_files(
            "operations follow-up",
            {"ops/systemd/houkago-ops-reconcile.service": "missing revision follow-up\n"})
        self.write_app_release("f" * 40)
        delivery_id, _ = self.write_job(self.worker.incoming, target_revision)

        self.assertEqual(1, self.worker.run())

        self.assertTrue((self.worker.failed / f"{delivery_id}.json").is_file())
        self.assertEqual(self.old_revision, self.current_revision())

    def test_app_revision_ahead_of_target_blocks_ops_reconcile(self):
        target_revision = self.commit_files(
            "operations target",
            {"ops/systemd/houkago-ops-reconcile.service": "ahead target\n"})
        app_revision = self.commit_files(
            "application ahead",
            {"src/main/java/example/App.java": "class App {}\n"})
        self.write_app_release(app_revision)
        delivery_id, _ = self.write_job(self.worker.incoming, target_revision)

        self.assertEqual(1, self.worker.run())

        self.assertTrue((self.worker.failed / f"{delivery_id}.json").is_file())
        self.assertEqual(self.old_revision, self.current_revision())

    def test_validation_failure_changes_no_live_file_or_state(self):
        delivery_id, _ = self.write_job(self.worker.incoming)
        target = self.config.installed("/etc/systemd/system/houkago-ops-reconcile.service")
        before = target.read_bytes()
        self.worker.fail_validation = True

        self.assertEqual(1, self.worker.run())

        self.assertEqual(before, target.read_bytes())
        self.assertEqual(self.old_revision, self.current_revision())
        self.assertTrue((self.worker.failed / f"{delivery_id}.json").is_file())
        self.assertEqual(self.old_revision, git(self.server, "rev-parse", "HEAD"))

    def test_live_nginx_validation_only_runs_for_nginx_changes(self):
        worker = ValidationScopeWorker(self.config)
        with tempfile.TemporaryDirectory(dir=self.worker.temporary) as directory:
            staged = worker.stage_revision(self.old_revision, Path(directory))
            workers = tuple(item for item in self.config.managed_files() if item.kind == "worker")
            nginx = tuple(item for item in self.config.managed_files() if item.kind == "nginx")

            worker.validate_live(staged, workers)
            self.assertNotIn(["nginx", "-t"], worker.commands)

            worker.validate_live(staged, nginx)
            self.assertIn(["nginx", "-t"], worker.commands)

    def test_private_staging_works_without_shared_spool_tmp(self):
        self.assertEqual(self.state / "work", self.worker.temporary)
        self.assertEqual(0o700, self.worker.temporary.stat().st_mode & 0o777)
        (self.spool / ".tmp").rmdir()
        self.write_job(self.worker.incoming)
        self.assertEqual(0, self.worker.run())
        self.assertEqual(self.new_revision, self.current_revision())
        self.assertEqual([], list(self.worker.temporary.iterdir()))

    def test_unsafe_worker_directory_blocks_reconcile_and_adopt(self):
        _, queued = self.write_job(self.worker.incoming)
        self.worker.temporary.chmod(0o770)
        with self.assertRaisesRegex(MODULE.ReconcileError, "unsafe_worker_directory"):
            self.worker.run()
        self.worker.temporary.rmdir()
        self.worker.temporary.symlink_to(self.spool / ".tmp", target_is_directory=True)
        with self.assertRaisesRegex(MODULE.ReconcileError, "unsafe_worker_directory"):
            self.worker.adopt(self.old_revision)
        self.assertTrue(queued.exists())
        self.assertEqual(self.old_revision, self.current_revision())

    def test_pending_app_transition_blocks_ops_before_mutating(self):
        _, queued = self.write_job(self.worker.incoming)
        (self.locks / "deployment-pending").touch()
        with self.assertRaisesRegex(MODULE.ReconcileError, "application_recovery_required"):
            self.worker.run()
        self.assertTrue(queued.exists())
        self.assertEqual(self.old_revision, self.current_revision())
        self.assertEqual([], self.worker.runtime_actions)

    def test_classifier_uses_privilege_drop_and_private_stdin(self):
        with tempfile.TemporaryDirectory(dir=self.worker.temporary) as directory:
            source = self.worker.materialize_target_classifier(self.new_revision, Path(directory))
            account = mock.Mock(pw_uid=1001, pw_gid=1001)
            with mock.patch.object(MODULE.os, "geteuid", return_value=0), \
                    mock.patch.object(MODULE.pwd, "getpwnam", return_value=account), \
                    mock.patch.object(self.worker, "run_command") as run:
                run.return_value.stdout = b"{}"
                with self.assertRaisesRegex(MODULE.ReconcileError, "invalid_output"):
                    self.worker.classify_range(source, self.old_revision, self.new_revision)
                args = run.call_args.args[0]
                self.assertEqual("setpriv", args[0])
                for option in ("--reuid=1001", "--regid=1001", "--clear-groups",
                               "--no-new-privs", "--bounding-set=-all", "-I"):
                    self.assertIn(option, args)
                self.assertNotIn(str(source), args)
                self.assertEqual(source, Path(run.call_args.kwargs["stdin"].name))
                self.assertEqual({"PATH": "/usr/bin:/bin"}, run.call_args.kwargs["environment"])
                account.pw_uid = 0
                with self.assertRaisesRegex(MODULE.ReconcileError, "unsafe_classifier_user"):
                    self.worker.classify_range(source, self.old_revision, self.new_revision)
                run.assert_called_once()

    def test_install_failure_restores_live_files_and_previous_state(self):
        delivery_id, _ = self.write_job(self.worker.incoming)
        target = self.config.installed("/etc/systemd/system/houkago-ops-reconcile.service")
        before = target.read_bytes()
        self.worker.fail_after_install = True

        self.assertEqual(1, self.worker.run())

        self.assertEqual(before, target.read_bytes())
        self.assertEqual(self.old_revision, self.current_revision())
        self.assertFalse(self.worker.previous_state_path.exists())
        self.assertTrue((self.worker.failed / f"{delivery_id}.json").is_file())
        self.assertEqual(self.new_revision, git(self.server, "rev-parse", "HEAD"))
        manifests = list(self.backups.glob("*/manifest.json"))
        self.assertEqual(1, len(manifests))
        manifest = json.loads(manifests[0].read_text())
        self.assertEqual(self.old_revision, manifest["previousOpsRevision"])

    def test_drift_blocks_reconcile_before_checkout_update(self):
        delivery_id, _ = self.write_job(self.worker.incoming)
        target = self.config.installed("/etc/systemd/system/houkago-content-sync.path")
        target.write_text("operator drift\n", encoding="utf-8")

        self.assertEqual(1, self.worker.run())

        self.assertEqual(self.old_revision, self.current_revision())
        self.assertEqual(self.old_revision, git(self.server, "rev-parse", "HEAD"))
        self.assertTrue((self.worker.failed / f"{delivery_id}.json").is_file())

    def test_domain_lock_contention_leaves_job_queued(self):
        delivery_id, path = self.write_job(self.worker.incoming)
        lock_path = self.spool / "worker.lock"
        with lock_path.open("a+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertEqual(0, self.worker.run())
        self.assertTrue(path.is_file())
        self.assertFalse((self.worker.processing / f"{delivery_id}.json").exists())

    def test_maintenance_lock_contention_leaves_job_queued_before_state_read(self):
        delivery_id, path = self.write_job(self.worker.incoming)
        with self.config.maintenance_lock.open("a+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertEqual(0, self.worker.run())
        self.assertTrue(path.is_file())
        self.assertFalse((self.worker.processing / f"{delivery_id}.json").exists())

    def test_interruption_restores_then_startup_requeues_orphan(self):
        delivery_id, path = self.write_job(self.worker.incoming)
        self.worker.interrupt_after_install = True

        with self.assertRaises(MODULE.WorkerInterrupted):
            self.worker.process_job(path)

        self.assertEqual(self.old_revision, self.current_revision())
        self.assertTrue((self.worker.processing / f"{delivery_id}.json").is_file())
        recovery_worker = FixtureWorker(self.config)
        self.assertEqual(0, recovery_worker.recover_orphans())
        self.assertTrue((recovery_worker.incoming / f"{delivery_id}.json").is_file())

    def test_duplicate_terminal_state_fails_without_overwrite(self):
        delivery_id, path = self.write_job(self.worker.incoming)
        terminal = self.worker.succeeded / f"{delivery_id}.json"
        terminal.write_text("terminal", encoding="utf-8")

        self.assertFalse(self.worker.process_job(path))

        self.assertEqual("terminal", terminal.read_text(encoding="utf-8"))
        self.assertTrue(any(self.worker.failed.glob(f"{delivery_id}*.json")))


if __name__ == "__main__":
    unittest.main(verbosity=2)
