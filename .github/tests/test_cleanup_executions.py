import json
import sys
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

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
        self.assertIn(unittest.mock.call("/exec-1:cancel", {"etag": "rev"}), api.call_args_list)
        op.assert_called_once_with("ops/cancel")
        self.gh.assert_called_once_with(["gh", "api", "repos/org/repo/actions/runs/42/attempts/1"])

    def test_unrelated_or_active_owner_never_cancelled(self):
        for field, value in (("creator", "other"), ("status", "in_progress"), ("path", "deploy.yml"),
                             ("owner", "org/repo/42/2"), ("database", "other")):
            with self.subTest(field=field):
                item = dict(self.item)
                attempt = dict(self.attempt)
                if field == "creator":
                    item[field] = value
                elif field in ("status", "path"):
                    attempt[field] = value
                else:
                    args = list(item["template"]["containers"][0]["args"])
                    args[3 if field == "owner" else 2] = value
                    item["template"] = {"containers": [{"args": args}]}
                self.gh.side_effect = lambda cmd: json.dumps(attempt)
                api = Mock(side_effect=[{"executions": [item]}, item])
                with self.assertRaises(SystemExit):
                    gate.cleanup(api, Mock(), self.env)
                self.assertEqual(api.call_count, 2)

    def test_failed_cancel_or_new_active_execution_blocks_progress(self):
        page = {"executions": [self.item]}
        for tail in ([{"name": "ops/cancel", "done": True, "error": {"code": 7}}],
                     [{"name": "ops/cancel", "done": True}, self.finished, page]):
            api = Mock(side_effect=[page, self.item, self.item, *tail])
            with self.assertRaises(SystemExit):
                gate.cleanup(api, Mock(), self.env)


if __name__ == "__main__":
    unittest.main()
