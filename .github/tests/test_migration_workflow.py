"""Offline tests for the actual dispatch steps; no GitHub, Google Cloud, or MySQL access."""

import json
import os
import shlex
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

import yaml


ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = yaml.load((ROOT / ".github/workflows/migrate.yml").read_text(), Loader=yaml.BaseLoader)
JOBS = WORKFLOW["jobs"]
UPSTREAM = "example/upstream"
MANAGED = "example/deployment-fork"
FIXTURE_SHA = "1" * 40
LEGACY_SHA = "2" * 40
DEPLOYED_SHA = "3" * 40
RELEASE_TAG = "release/v1"
MANAGED_RUN = {"path": ".github/workflows/deploy.yaml", "event": "workflow_dispatch", "status": "completed",
               "conclusion": "success", "head_sha": DEPLOYED_SHA, "head_branch": RELEASE_TAG, "run_attempt": 2}
INSTANCE = "approved-sql:region:instance"


def step(job, step_id):
    return next(s for s in JOBS[job]["steps"] if s.get("id") == step_id)


class MigrationWorkflowTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.temp = Path(temp.name)
        self.stub("gh", '''case "$2" in
  "repos/$GITHUB_REPOSITORY/environments/$TIER")
    printf '%s\\n' "${FOUND_TIER-$TIER}"; exit "${LOOKUP_STATUS:-0}" ;;
  "repos/$GITHUB_REPOSITORY/actions/workflows/deploy.yml/runs?per_page=1")
    printf '%s\\n' "$DEPLOY_ROW"; exit "${DEPLOY_STATUS:-0}" ;;
  "repos/$GITHUB_REPOSITORY/commits/tags%2Frelease%2Fv1")
    printf '%s\\n' "$TAG_SHA"; exit "${TAG_STATUS:-0}" ;;
  "repos/$GITHUB_REPOSITORY/actions/runs/42")
    printf '%s\\n' "$RUN_JSON"; exit "${RUN_STATUS:-0}" ;;
  "repos/$GITHUB_REPOSITORY/actions/runs/42/attempts/2/jobs")
    printf '%s\\n' "$JOBS_JSON"; exit "${JOBS_STATUS:-0}" ;;
  *) echo "Unexpected GitHub request: $*" >&2; exit 2 ;;
esac''')

    def stub(self, name, body):
        executable = self.temp / name
        executable.write_text("#!/bin/sh\n" + body + "\n")
        executable.chmod(0o700)

    def shell(self, script, error=None, **env):
        output = self.temp / "output"
        output.write_text("")
        result = subprocess.run(
            ["bash", "-eo", "pipefail", "-c", script], cwd=self.temp,
            env={"PATH": f"{self.temp}:/usr/bin:/bin", "GITHUB_OUTPUT": str(output),
                 "GITHUB_STEP_SUMMARY": str(self.temp / "summary"), **env},
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, check=False,
        )
        if error is None:
            self.assertEqual(result.returncode, 0, result.stdout)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertIn(error, result.stdout)
        return dict(line.split("=", 1) for line in output.read_text().splitlines())

    def route(self, tier, ref, *, fork=False, operation="check-configuration", **overrides):
        env = dict(GITHUB_REPOSITORY=MANAGED if fork else UPSTREAM, IS_FORK=str(fork).lower(), TIER=tier,
                   OPERATION=operation, WRITERS_QUIESCED="false", REF_PROTECTED="true", GITHUB_REF=ref,
                   DEFAULT_BRANCH="main", GITHUB_SHA=FIXTURE_SHA, DEPLOY_ROW=f"47389577374\tsuccess\t{LEGACY_SHA}")
        return self.shell(step("tier", "lookup")["run"], **{**env, **overrides})

    def test_normal_routes_use_the_exact_dispatch_commit(self):
        for tier, ref in (("dev", "refs/heads/dev"), ("qa", "refs/heads/release_qa")):
            for operation in ("check-configuration", "migrate"):
                with self.subTest(tier=tier, operation=operation):
                    route = self.route(tier, ref, operation=operation, DEPLOY_STATUS="1",
                                       WRITERS_QUIESCED="false" if tier == "dev" else "true")
                    self.assertEqual(route, {"name": tier, "release_sha": FIXTURE_SHA})

    def test_unavailable_routes_never_publish_an_environment(self):
        for fork, tier in ((False, "stage"), (False, "prod"), (True, "dev"), (True, "qa"), (False, "copilot")):
            with self.subTest(fork=fork, tier=tier):
                self.assertEqual(self.route(tier, "refs/heads/main", fork=fork, error="Unsupported tier"), {})
        self.route("dev", "refs/heads/dev", operation="typo", error="Choose check-configuration or migrate")
        for overrides in ({"FOUND_TIER": "dev-other"}, {"LOOKUP_STATUS": "1"}):
            self.assertEqual(self.route("dev", "refs/heads/dev", error="Cannot verify the existing", **overrides), {})

    def test_writes_require_protected_tier_ref_and_nondev_writer_hold(self):
        for tier, ref in (("dev", "refs/heads/main"), ("qa", "refs/heads/release_dev")):
            self.assertEqual(self.route(tier, ref, operation="migrate", WRITERS_QUIESCED="true",
                                        error="tier's deployed branch"), {})
        self.route("qa", "refs/heads/main", REF_PROTECTED="false")
        self.assertEqual(self.route("qa", "refs/heads/main", operation="migrate", REF_PROTECTED="false",
                                    WRITERS_QUIESCED="true", error="protected workflow ref"), {})
        self.assertEqual(self.route("qa", "refs/heads/main", operation="migrate", error="drained writers"), {})

    def managed_route(self, tier, ref="refs/heads/main", *, run=MANAGED_RUN, deployed_to=None, **overrides):
        job = {"name": "Deploy", "head_sha": DEPLOYED_SHA, "conclusion": "success",
               "steps": [{"name": f"Deploy App - {deployed_to or tier}", "conclusion": "success"}]}
        env = dict(RELEASE_TAG=RELEASE_TAG, DEPLOY_RUN_ID="42", TAG_SHA=DEPLOYED_SHA,
                   RUN_JSON=json.dumps(run), JOBS_JSON=json.dumps({"jobs": [job]}))
        return self.route(tier, ref, fork=True, **{**env, **overrides})

    def test_managed_tiers_use_verified_tag_commit_and_dispatch_from_default_branch(self):
        for tier in ("stage", "prod"):
            with self.subTest(tier=tier):
                selected = {"name": tier, "release_sha": DEPLOYED_SHA}
                self.assertEqual(self.managed_route(tier, REF_PROTECTED="false"), selected)
                self.assertEqual(self.managed_route(tier, operation="migrate", WRITERS_QUIESCED="true"), selected)
                self.assertEqual(self.managed_route(tier, f"refs/tags/{RELEASE_TAG}", operation="migrate",
                                                    WRITERS_QUIESCED="true", error="from the default branch"), {})
                self.assertEqual(self.managed_route(tier, operation="migrate", error="drained writers"), {})
                self.assertEqual(self.managed_route(tier, operation="migrate", WRITERS_QUIESCED="true",
                                                    REF_PROTECTED="false", error="protected workflow ref"), {})

    def test_managed_tiers_reject_each_others_deployments_from_the_same_tag(self):
        for tier, deployed_to in (("prod", "stage"), ("stage", "prod")):
            with self.subTest(tier=tier):
                self.assertEqual(self.managed_route(tier, deployed_to=deployed_to, operation="migrate",
                                                    WRITERS_QUIESCED="true",
                                                    error=f"did not successfully deploy to {tier}"), {})

    def test_managed_tiers_reject_missing_or_mismatched_deployment_evidence(self):
        for overrides, error in (
            ({"RELEASE_TAG": ""}, "valid release tag"),
            ({"DEPLOY_RUN_ID": "42/jobs"}, "numeric deployment run ID"),
            ({"TAG_STATUS": "1"}, "Could not resolve the release tag"),
            ({"TAG_SHA": FIXTURE_SHA}, "successful CBIIT app deployment"),
            ({"RUN_STATUS": "1"}, "successful CBIIT app deployment"),
            ({"run": {**MANAGED_RUN, "path": ".github/workflows/deploy.yml"}}, "successful CBIIT app deployment"),
            ({"run": {**MANAGED_RUN, "head_branch": "another-tag"}}, "successful CBIIT app deployment"),
            ({"run": {**MANAGED_RUN, "conclusion": "failure"}}, "successful CBIIT app deployment"),
            ({"JOBS_STATUS": "1"}, "did not successfully deploy to prod"),
        ):
            with self.subTest(overrides=overrides):
                self.assertEqual(self.managed_route("prod", operation="migrate", WRITERS_QUIESCED="true",
                                                    error=error, **overrides), {})

    def test_legacy_qa_uses_only_the_recorded_successful_deployment(self):
        for operation in ("check-configuration", "migrate"):
            self.assertEqual(self.route("qa", "refs/heads/main", operation=operation, WRITERS_QUIESCED="true"),
                             {"name": "qa", "release_sha": LEGACY_SHA})
        for row in ("", f"999\tsuccess\t{LEGACY_SHA}", f"47389577374\tfailure\t{LEGACY_SHA}"):
            self.assertEqual(self.route("qa", "refs/heads/main", DEPLOY_ROW=row, error="legacy QA deployment"), {})
        self.route("qa", "refs/heads/main", DEPLOY_STATUS="1", error="Could not verify the legacy")
        self.route("qa", "refs/heads/main", DEPLOY_ROW="47389577374\tsuccess\tmain", error="immutable")
        self.route("dev", "refs/heads/dev", GITHUB_SHA=FIXTURE_SHA + "\nother=value", error="immutable")

    def test_qa_requires_only_the_five_deployment_secrets(self):
        settings = step("configuration", "settings")
        required = ("PROJECT_ID", "WORKLOAD_IDENTITY_PROVIDER", "SERVICE_ACCOUNT", "CLOUD_SQL_INSTANCES", "ENV_FILE")
        env = {f"HAS_{name}": "true" for name in required}
        self.assertEqual({k: v for k, v in settings["env"].items() if k.startswith("HAS_")},
                         {f"HAS_{name}": "${{ secrets." + name + " != '' }}" for name in required})
        self.assertEqual(step("tier", "approvals")["if"], "inputs.environment != 'qa'")
        self.shell(settings["run"], TIER="qa", RELEASE_SHA=LEGACY_SHA, **env)
        self.shell(settings["run"], TIER="qa", RELEASE_SHA="", error="did not receive the selected", **env)
        env.update(HAS_PROJECT_ID="false", HAS_ENV_FILE="false")
        self.shell(settings["run"], TIER="qa", RELEASE_SHA=LEGACY_SHA, error="PROJECT_ID ENV_FILE", **env)

    def test_qa_uses_isolated_target_but_other_tiers_still_require_approvals(self):
        env = dict(TIER="qa", APP_PROJECT="approved-app", INSTANCE=INSTANCE, GITHUB_RUN_ATTEMPT="1",
                   ALLOWED_APP_DIGEST="", ALLOWED_SQL_DIGEST="")
        run = step("Migrate", "target")["run"]
        self.shell(run, **env)
        self.shell(run, error="one Cloud SQL connection name", **{**env, "INSTANCE": INSTANCE + "," + INSTANCE})
        self.shell(run, error="app project", **{**env, "APP_PROJECT": ""})
        self.shell(run, error="new dispatch", **{**env, "GITHUB_RUN_ATTEMPT": "2"})

        approvals = step("tier", "approvals")["run"]
        for app, sql in (("", "sql"), ("app", "")):
            self.assertEqual(self.shell(approvals, APP=app, SQL=sql, error="Missing independent"), {})
        digests = self.shell(approvals, APP="approved-app", SQL="approved-sql")
        for tier in ("dev", "stage", "prod"):
            self.shell(run, error="independent approval", **{**env, "TIER": tier})
            selected = {**env, "TIER": tier, "ALLOWED_APP_DIGEST": digests["app_digest"],
                        "ALLOWED_SQL_DIGEST": digests["sql_digest"]}
            self.shell(run, **selected)
            for change in ({"APP_PROJECT": "Approved-app"}, {"INSTANCE": "other:region:instance"}):
                self.shell(run, error="independent approval", **{**selected, **change})

    def test_image_build_uses_only_the_approved_commit(self):
        releases = self.shell("""
            git init -q .
            echo dispatched > Dockerfile
            git add Dockerfile
            git -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm dispatch
            echo "dispatch=$(git rev-parse HEAD)" >> "$GITHUB_OUTPUT"
            git init -q migration-release
            cd migration-release
            echo approved > Dockerfile
            git add Dockerfile
            git -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm release
            echo "sha=$(git rev-parse HEAD)" >> "$GITHUB_OUTPUT"
            echo uncommitted > Dockerfile
        """)
        self.stub("docker", 'test "$1" = build && cat > context.tar')
        build = step("Migrate", "build")["run"]
        self.shell(build, GITHUB_SHA=releases["dispatch"], RELEASE_SHA=FIXTURE_SHA, error="not the approved release")
        self.assertFalse((self.temp / "context.tar").exists())
        for sha, content in ((releases["dispatch"], b"dispatched\n"), (releases["sha"], b"approved\n")):
            self.assertEqual(self.shell(build, GITHUB_SHA=releases["dispatch"], RELEASE_SHA=sha), {"sha": sha})
            with tarfile.open(self.temp / "context.tar") as archive:
                self.assertEqual(archive.extractfile("Dockerfile").read(), content)

    def test_connected_target_uses_env_file_socket_and_live_schema(self):
        check = shlex.split(step("Migrate", "verify")["run"])[-1]  # Image's python3 -c payload
        db = MagicMock(vendor="mysql")
        cursor = db.cursor.return_value.__enter__.return_value
        read_text = Path.read_text

        def read_fixture(path, *args, **kwargs):
            return config if path == Path("/app/.env") else read_text(path, *args, **kwargs)

        for config, host, configured_db, live_db, error in (
            ('DATABASE_NAME="qa_db"', "/cloudsql/" + INSTANCE, "qa_db", "qa_db", None),
            ("OTHER=x", "", "", "", "invalid DATABASE_NAME"),
            ("DATABASE_NAME=qa_db\nbroken entry", "", "", "", "Malformed entry"),
            ("DATABASE_NAME=qa_db", "/cloudsql/other", "qa_db", "qa_db", "settings do not match"),
            ("DATABASE_NAME=qa_db", "/cloudsql/" + INSTANCE, "dev", "qa_db", "settings do not match"),
            ("DATABASE_NAME=qa_db", "/cloudsql/" + INSTANCE, "qa_db", "dev", "unexpected database"),
        ):
            with self.subTest(config=config, host=host, live_db=live_db):
                db.settings_dict = {"HOST": host, "NAME": configured_db}
                cursor.fetchone.return_value = (live_db,)
                with (patch.dict("sys.modules", {"django.db": MagicMock(connection=db)}),
                      patch.object(Path, "read_text", read_fixture),
                      patch.dict(os.environ, INSTANCE=INSTANCE), patch("builtins.print")):
                    if error:
                        with self.assertRaisesRegex(SystemExit, error):
                            exec(check, {})
                    else:
                        exec(check, {})
                        cursor.execute.assert_called_once_with("SELECT DATABASE()")
        with (patch.dict("sys.modules", {"django.db": MagicMock(connection=db)}),
              patch("importlib.metadata.version", return_value="9.9"),
              self.assertRaisesRegex(SystemExit, "approved django-dotenv")):
            exec(check, {})

    def test_backup_must_be_created_then_uniquely_verified_on_the_target(self):
        self.stub("gcloud", """echo "$*" >> calls
case "$3" in
  create) exit "$CREATE_STATUS" ;;
  list) printf '%s\\n' "$ROWS"; exit "$LIST_STATUS" ;;
  *) exit 2 ;;
esac""")
        env = dict(INSTANCE=INSTANCE, GITHUB_REPOSITORY=MANAGED, GITHUB_RUN_ID="42", GITHUB_RUN_ATTEMPT="1",
                   GITHUB_SHA=FIXTURE_SHA, CREATE_STATUS="0", LIST_STATUS="0")
        description = f"pre-migrate {MANAGED} 42/1 ({FIXTURE_SHA[:7]})"
        row = f"57\tSUCCESSFUL\t{description}"
        (self.temp / ".github").symlink_to(ROOT / ".github", target_is_directory=True)
        run = step("Migrate", "backup")["run"]
        for rows, create, listing, success in (
            (row, "0", "0", True), ("", "0", "0", False), (row + "\n" + row, "0", "0", False),
            (row.replace("SUCCESSFUL", "RUNNING"), "0", "0", False),
            (row.replace("42/1", "41/1"), "0", "0", False), (row, "1", "0", False), (row, "0", "1", False),
        ):
            with self.subTest(rows=rows, create=create, listing=listing):
                calls = self.temp / "calls"
                calls.write_text("")
                output = self.shell(run, error=None if success else "", **{
                    **env, "ROWS": rows, "CREATE_STATUS": create, "LIST_STATUS": listing})
                self.assertEqual(output.get("id"), "57" if success else None)
                commands = calls.read_text().splitlines()
                self.assertEqual([cmd.split()[2] for cmd in commands], ["create"] if create == "1" else ["create", "list"])
                for cmd in commands:
                    self.assertIn("--project=approved-sql --instance=instance", cmd)
                    self.assertIn(description, cmd)

    def test_dispatch_cannot_skip_configuration_target_or_backup(self):
        self.assertEqual(list(WORKFLOW["on"]), ["workflow_dispatch"])
        inputs = WORKFLOW["on"]["workflow_dispatch"]["inputs"]
        self.assertEqual(inputs["operation"]["default"], "check-configuration")
        self.assertEqual(inputs["writers_quiesced"]["default"], "false")
        self.assertNotIn("environment", JOBS["tier"])
        self.assertEqual(JOBS["configuration"]["needs"], "tier")
        self.assertEqual(JOBS["configuration"]["permissions"], {})
        job = JOBS["Migrate"]
        self.assertEqual(job["needs"], ["tier", "configuration"])
        self.assertEqual(job["if"], "inputs.operation == 'migrate'")
        for bound in (job, JOBS["configuration"]):
            self.assertEqual(bound["environment"], "${{ needs.tier.outputs.name }}")
        checkout = next(s for s in job["steps"] if s.get("with", {}).get("path") == "migration-release")
        self.assertEqual(checkout["with"]["ref"], "${{ env.RELEASE_SHA }}")
        self.assertEqual(checkout["if"], "env.RELEASE_SHA != github.sha")
        self.assertEqual(job["env"]["RELEASE_SHA"], "${{ needs.tier.outputs.release_sha }}")
        gates = ["target", "build", "auth", "verify", "backup", "migrate"]
        self.assertEqual([s["id"] for s in job["steps"] if s.get("id") in gates], gates)
        for gate in gates:
            self.assertNotIn("continue-on-error", step("Migrate", gate))
            self.assertNotIn("if", step("Migrate", gate))

    def test_summary_distinguishes_the_dispatch_and_legacy_application_commits(self):
        run = next(s["run"] for s in JOBS["Migrate"]["steps"] if s.get("name") == "Summary")
        self.shell(run, TIER="qa", GITHUB_REF="refs/heads/main", GITHUB_SHA=FIXTURE_SHA,
                   RELEASE_SHA=LEGACY_SHA, BUILT_SHA=LEGACY_SHA)
        summary = (self.temp / "summary").read_text()
        self.assertIn(f"| Dispatch commit | `{FIXTURE_SHA}` |", summary)
        self.assertIn(f"| Built migration commit | `{LEGACY_SHA}` |", summary)


if __name__ == "__main__":
    unittest.main()
