import io
import json
import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import Mock, call, patch
from urllib.parse import urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import cleanup_executions as gate


class CleanupTests(unittest.TestCase):
    env = dict(DISPATCHER="dispatcher", INSTANCE="instance", DATABASE="db",
               GITHUB_REPOSITORY="org/repo", GITHUB_RUN_NUMBER="10",
               GITHUB_RUN_ID="42", GITHUB_RUN_ATTEMPT="2")

    def setUp(self):
        self.item = dict(name="exec-1", uid="unique", creator="dispatcher", etag="rev",
                         template={"containers": [{"args": ["enter", "instance", "db", "org/repo/42/1"]}]})
        self.attempt = dict(id=42, run_attempt=1, run_number=10, path=".github/workflows/migrate.yml",
                            status="completed")
        self.gh = self.enter_patch(gate.subprocess, "check_output",
                                   side_effect=lambda cmd: json.dumps(self.attempt))
        self.enter_patch(gate.time, "sleep")
        self.http = self.enter_patch(gate, "urlopen", side_effect=AssertionError("Unexpected HTTP request"))
        self.finished = dict(self.item, completionTime="2026-01-01T00:00:00Z", runningCount=0)

    def enter_patch(self, obj, attr, **kwargs):
        p = patch.object(obj, attr, **kwargs)
        self.addCleanup(p.stop)
        return p.start()

    def test_paginated_cancel_and_positive_confirmation(self):
        page = {"executions": [self.item]}
        api = Mock(side_effect=[{"nextPageToken": "more"}, page, self.item, self.item,
                                {"name": "ops/cancel"}, dict(self.finished, runningCount=1),
                                self.finished, {"executions": [self.finished]}])
        op = Mock(return_value={"name": "ops/cancel", "done": True})
        gate.cleanup(api, op, self.env)
        self.assertIn("pageToken=more", api.call_args_list[1].args[0])
        self.assertIn(call("/exec-1:cancel", {"etag": "rev"}), api.call_args_list)
        op.assert_called_once_with("ops/cancel")
        self.gh.assert_called_once_with(["gh", "api", "repos/org/repo/actions/runs/42/attempts/1"])

    def test_running_drain_from_a_completed_previous_workflow_run(self):
        """Real CLI entrypoint, simulated Google token, Cloud Run HTTP and GitHub lookup."""
        self.item["template"]["containers"][0]["args"] = ["drain", "instance", "db", "org/repo/41/3", "100"]
        previous = dict(self.attempt, id=41, run_attempt=3, run_number=9)
        self.gh.side_effect = ["offline-token\n", json.dumps(previous)]
        parent = "/v2/projects/app/locations/region/jobs/ctb-control/executions"
        execution = parent + "/exec-1"
        operation = "projects/app/locations/region/operations/cancel-1"
        exchanges = [
            ("GET", parent, {"executions": [self.item]}),
            ("GET", execution, self.item), ("GET", execution, self.item),
            ("POST", execution + ":cancel", {"name": operation}),
            ("GET", "/v2/" + operation, {"name": operation, "done": True}),
            ("GET", execution, dict(self.item, runningCount=1)),
            ("GET", execution, self.finished),
            ("GET", parent, {"executions": [self.finished]}),
        ]

        def fake_http(req, timeout):
            method, path, result = exchanges.pop(0)
            self.assertEqual((req.get_method(), urlsplit(req.full_url).netloc, urlsplit(req.full_url).path),
                             (method, "run.googleapis.com", path))
            if method == "POST":
                self.assertEqual(json.loads(req.data), {"etag": "rev"})
            return io.BytesIO(json.dumps(result).encode())

        self.http.side_effect = fake_http
        env = dict(self.env, APP_PROJECT="app", MAINTENANCE_REGION="region", MAINTENANCE_JOB="ctb-control")
        with patch.dict(gate.os.environ, env, clear=True):
            gate.main()
        self.assertEqual(exchanges, [])
        self.assertEqual(self.gh.call_args_list, [
            call(["gcloud", "auth", "print-access-token"], text=True),
            call(["gh", "api", "repos/org/repo/actions/runs/41/attempts/3"]),
        ])

    def test_empty_inventory_or_only_completed_history_needs_no_cancellation(self):
        for page in ({}, {"executions": [self.finished]}):
            with self.subTest(page=page):
                api = Mock(side_effect=[page, page])
                op = Mock()
                gate.cleanup(api, op, self.env)
                self.gh.assert_not_called()
                op.assert_not_called()
                self.assertTrue(all(c.args[0].startswith("?") for c in api.call_args_list))

    def test_old_execution_finishes_before_cancel(self):
        for details in ([self.finished], [self.item, self.finished, self.finished]):
            api = Mock(side_effect=[{"executions": [self.item]}, *details, {}])
            gate.cleanup(api, Mock(), self.env)
            self.assertFalse(any(":cancel" in c.args[0] for c in api.call_args_list))

    def test_all_owners_must_be_verified_before_any_cancellation(self):
        foreign = dict(self.item, name="exec-2", uid="another", creator="other")
        api = Mock(side_effect=[{"executions": [self.item, foreign]}, self.item, foreign])
        with self.assertRaisesRegex(SystemExit, "creator"):
            gate.cleanup(api, Mock(), self.env)
        self.assertFalse(any(":cancel" in c.args[0] for c in api.call_args_list))

    def test_multiple_orphans_all_stopped_before_final_scan(self):
        second = dict(self.item, name="exec-2", uid="two",
                      template={"containers": [{"args": ["leave", "instance", "db", "org/repo/42/1"]}]})
        page = {"executions": [self.item, second]}
        api = Mock(side_effect=[page, self.item, second,
                                self.item, {"name": "ops/1", "done": True},
                                second, {"name": "ops/2", "done": True},
                                self.finished, dict(self.finished, uid="two"), {}])
        gate.cleanup(api, Mock(), self.env)
        self.assertEqual([c.args[0] for c in api.call_args_list if ":cancel" in c.args[0]],
                         ["/exec-1:cancel", "/exec-2:cancel"])
        self.assertTrue(api.call_args_list[-1].args[0].startswith("?"))

    def test_still_running_execution_cannot_pass_even_after_cancel_acknowledgment(self):
        page = {"executions": [self.item]}
        api = Mock(side_effect=[page, self.item, self.item, {"name": "ops/1", "done": True},
                                dict(self.item, runningCount=1)])
        # Model interruption by the Actions step deadline without waiting five minutes.
        gate.time.sleep.side_effect = TimeoutError("step deadline")
        with self.assertRaises(TimeoutError):
            gate.cleanup(api, Mock(), self.env)
        self.assertEqual(api.call_args_list[-1], call("/exec-1"))

    def test_changed_execution_identity_or_missing_fingerprint_blocks_cancellation(self):
        for details in ([dict(self.item, uid="different")], [self.item, dict(self.item, etag="")]):
            api = Mock(side_effect=[{"executions": [self.item]}, *details])
            with self.assertRaises(SystemExit):
                gate.cleanup(api, Mock(), self.env)
            self.assertFalse(any(":cancel" in c.args[0] for c in api.call_args_list))

    def test_unavailable_cloud_inventory_or_github_owner_fails_closed(self):
        for replies in ([PermissionError("cannot list")], [{"executions": [self.item]}, self.item]):
            self.gh.side_effect = subprocess.CalledProcessError(1, ["gh", "api"])
            api = Mock(side_effect=replies)
            with self.assertRaises((PermissionError, subprocess.CalledProcessError)):
                gate.cleanup(api, Mock(), self.env)
            self.assertFalse(any(":cancel" in c.args[0] for c in api.call_args_list))

    def test_unrelated_or_active_owner_never_cancelled(self):
        for field, value in (("creator", "other"), ("status", "in_progress"), ("status", "queued"),
                             ("path", "deploy.yml"), ("owner", "other/repo/42/1"),
                             ("owner", "invalid"), ("owner", "org/repo/42/2"),
                             ("instance", "other"), ("database", "other"), ("action", "unrelated"),
                             ("id", 100), ("run_attempt", 5)):
            with self.subTest(field=field, value=value):
                item = dict(self.item)
                attempt = dict(self.attempt)
                if field == "creator":
                    item[field] = value
                elif field in ("status", "path", "id", "run_attempt"):
                    attempt[field] = value
                else:
                    args = list(item["template"]["containers"][0]["args"])
                    args[{"action": 0, "instance": 1, "database": 2, "owner": 3}[field]] = value
                    item["template"] = {"containers": [{"args": args}]}
                    if field == "owner" and value == "org/repo/42/2":
                        attempt["run_attempt"] = 2
                self.gh.side_effect = lambda cmd: json.dumps(attempt)
                api = Mock(side_effect=[{"executions": [item]}, item])
                with self.assertRaises(SystemExit):
                    gate.cleanup(api, Mock(), self.env)
                self.assertEqual(api.call_count, 2)

    def test_failed_cancel_or_new_active_execution_blocks_progress(self):
        page = {"executions": [self.item]}
        for tail in ([{}], [PermissionError("cancel denied")],
                     [{"name": "ops/cancel", "done": True, "error": {"code": 7}}],
                     [{"name": "ops/cancel", "done": True}, PermissionError("cannot verify stopped")],
                     [{"name": "ops/cancel", "done": True}, self.finished, page]):
            api = Mock(side_effect=[page, self.item, self.item, *tail])
            with self.assertRaises((SystemExit, PermissionError)):
                gate.cleanup(api, Mock(), self.env)


if __name__ == "__main__":
    unittest.main()
