"""Offline tests for the actual dispatch steps; no GitHub, Google Cloud, or MySQL access."""

import hashlib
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
GUARDS = yaml.load((ROOT / ".github/workflows/migration-project-guards.yml").read_text(), Loader=yaml.BaseLoader)
UPSTREAM = "CBIIT/nci-webtools-dceg-ctb"
MANAGED = UPSTREAM + "-cbiit-managed"
FIXTURE_SHA = "1" * 40
INSTANCE = "approved-sql:region:instance"


def step(job, step_id):
    return next(s for s in JOBS[job]["steps"] if s.get("id") == step_id)


class MigrationWorkflowTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.temp = Path(temp.name)
        self.stub("gh", 'printf "%s\\n" "$NAMES"; exit "${LOOKUP_STATUS:-0}"')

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

    def route(self, repo, tier, operation="migrate", **overrides):
        env = dict(GITHUB_REPOSITORY=repo, TIER=tier, OPERATION=operation, WRITERS_QUIESCED="false",
                   DEFAULT_BRANCH="main", GITHUB_REF="refs/heads/main", NAMES="dev\nqa\nstage\nprod\ncopilot")
        return self.shell(step("tier", "lookup")["run"], **{**env, **overrides})

    def settings(self, route, **overrides):
        env = {key: "true" for key in step("configuration", "settings")["env"] if key.startswith("HAS_")}
        env.update(TIER=route["name"], APP_GUARD=route["app_guard"], SQL_GUARD=route["sql_guard"],
                   RELEASE_PIN=route["release_pin"], RELEASE_VARIABLE=route["release_variable"],
                   CONFIGURED_SHA=FIXTURE_SHA)
        return self.shell(step("configuration", "settings")["run"], **{**env, **overrides})

    def test_allowed_routes_select_independent_guards_and_exact_release(self):
        for tier, repo, sha in (
            ("dev", UPSTREAM, "c5470653fb356f668941fac7af106f3f9a574e64"),
            ("qa", UPSTREAM, "b983b281f5aa67ccbe6fea41eeddbd5f4b469055"),
            ("stage", MANAGED, FIXTURE_SHA), ("prod", MANAGED, FIXTURE_SHA),
        ):
            for operation in ("check-configuration", "migrate"):
                with self.subTest(tier=tier, operation=operation):
                    confirm = "true" if tier != "dev" and operation == "migrate" else "false"
                    route = self.route(repo, tier, operation, WRITERS_QUIESCED=confirm)
                    self.assertEqual(route["name"], tier)
                    for role in ("app", "sql"):
                        guard = "GCP_DEV_PROJECT_ID" if tier == "dev" else f"GCP_{tier.upper()}_{role.upper()}_PROJECT_ID"
                        self.assertEqual(route[f"{role}_guard"], guard)
                    if repo == MANAGED:
                        self.assertEqual(route["release_variable"], f"MIGRATION_{tier.upper()}_RELEASE_SHA")
                    self.assertEqual(self.settings(route), {"release_sha": sha})

    def test_unavailable_routes_never_publish_an_environment(self):
        for repo, tiers in ((UPSTREAM, ("stage", "prod", "copilot", "")), (MANAGED, ("dev", "qa")),
                            ("another/ctb", ("dev", "prod"))):
            for tier in tiers:
                for operation in ("check-configuration", "migrate"):
                    with self.subTest(repo=repo, tier=tier, operation=operation):
                        self.assertEqual(self.route(repo, tier, operation, error="Unsupported repository/tier"), {})
        self.assertEqual(self.route(UPSTREAM, "dev", "typo", error="Choose check-configuration or migrate"), {})
        self.assertEqual(self.route(UPSTREAM, "dev", NAMES="dev-other", error="is not configured"), {})
        self.assertEqual(self.route(UPSTREAM, "dev", LOOKUP_STATUS="1", error="Could not list"), {})

    def test_write_dispatch_requires_default_branch_and_nondev_writer_hold(self):
        for repo, tier in ((UPSTREAM, "qa"), (MANAGED, "stage"), (MANAGED, "prod")):
            with self.subTest(tier=tier):
                self.assertEqual(self.route(repo, tier, error="all writers are stopped"), {})
        self.assertEqual(self.route(UPSTREAM, "dev", GITHUB_REF="refs/tags/main", error="default branch"), {})

    def test_missing_guards_and_missing_or_mutable_managed_releases_block(self):
        route = self.route(MANAGED, "prod", "check-configuration")
        for setting in ("APP", "SQL"):
            self.settings(route, **{f"HAS_{setting}_GUARD": "false"}, error=f"GCP_PROD_{setting}_PROJECT_ID")
        self.settings(route, HAS_ENV_FILE="false", error="ENV_FILE")
        for invalid in ("", "main", "abc1234", FIXTURE_SHA + "\nother=value"):
            with self.subTest(invalid=invalid):
                self.assertEqual(self.settings(route, CONFIGURED_SHA=invalid, error="MIGRATION_PROD_RELEASE_SHA"), {})

    def test_qa_uses_repository_variables_without_secret_fallback(self):
        guard_job = JOBS["project_guards"]
        self.assertNotIn("environment", guard_job)
        self.assertNotIn("environment", GUARDS["jobs"]["guards"])
        self.assertEqual(guard_job["uses"], "./.github/workflows/migration-project-guards.yml")
        route = self.route(UPSTREAM, "qa", "check-configuration")
        for role in ("app", "sql"):
            name = route[f"{role}_guard"]
            selection = f"case(needs.tier.outputs.name == 'qa', vars.{name}, secrets[needs.tier.outputs.{role}_guard])"
            self.assertEqual(guard_job["secrets"][f"{role}_project"], "${{ " + selection + " }}")
            output = f"needs.project_guards.outputs.{role}_digest"
            self.assertEqual(step("configuration", "settings")["env"][f"HAS_{role.upper()}_GUARD"],
                             "${{ " + output + " != '' }}")
            self.assertEqual(step("Migrate", "target")["env"][f"ALLOWED_{role.upper()}_DIGEST"], "${{ " + output + " }}")

    def project_digests(self, app, sql):
        return self.shell(GUARDS["jobs"]["guards"]["steps"][0]["run"], APP_PROJECT=app, SQL_PROJECT=sql)

    def test_only_nonempty_approved_ids_produce_fingerprints(self):
        route = self.route(UPSTREAM, "qa", "check-configuration")
        for app, sql in (("", "sql-owner"), ("app-owner", ""), ("", ""), ("same-owner", "same-owner")):
            with self.subTest(app=app, sql=sql):
                result = self.project_digests(app, sql)
                self.assertEqual(result, {f"{role}_digest": hashlib.sha256(value.encode()).hexdigest()
                                          for role, value in (("app", app), ("sql", sql)) if value})
                settings = {f"HAS_{role.upper()}_GUARD": str(f"{role}_digest" in result).lower()
                            for role in ("app", "sql")}
                missing = [route[f"{role}_guard"] for role in ("app", "sql") if f"{role}_digest" not in result]
                self.settings(route, error=" ".join(missing) if missing else None, **settings)

    def test_target_rejects_misdirection_and_stale_confirmations(self):
        guards = self.project_digests("approved-app", "approved-sql")
        env = dict(TIER="qa", APP_PROJECT="approved-app", INSTANCE=INSTANCE, RELEASE_SHA=FIXTURE_SHA,
                   ALLOWED_APP_DIGEST=guards["app_digest"], ALLOWED_SQL_DIGEST=guards["sql_digest"], GITHUB_RUN_ATTEMPT="1")
        run = step("Migrate", "target")["run"]
        self.shell(run, **env)
        for changes, error in (
            ({"APP_PROJECT": "approved-sql"}, "approved app project"),
            ({"INSTANCE": "approved-app:region:instance"}, "approved SQL project"),
            ({"APP_PROJECT": "Approved-app"}, "approved app project"),
            ({"APP_PROJECT": "", "ALLOWED_APP_DIGEST": ""}, "approved app project"),
            ({"ALLOWED_SQL_DIGEST": ""}, "approved SQL project"),
            ({"INSTANCE": INSTANCE + "," + INSTANCE}, "one Cloud SQL connection name"),
            ({"RELEASE_SHA": ""}, "immutable release SHA"),
            ({"GITHUB_RUN_ATTEMPT": "2"}, "new dispatch"),
        ):
            with self.subTest(changes=changes):
                self.shell(run, error=error, **{**env, **changes})

    def test_image_build_uses_only_the_approved_commit(self):
        release = self.shell("""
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
        self.shell(build, RELEASE_SHA=FIXTURE_SHA, error="not the approved release")
        self.assertFalse((self.temp / "context.tar").exists())
        self.assertEqual(self.shell(build, RELEASE_SHA=release["sha"]), release)
        with tarfile.open(self.temp / "context.tar") as archive:
            self.assertEqual(archive.extractfile("Dockerfile").read(), b"approved\n")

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
        self.assertEqual(JOBS["project_guards"]["needs"], "tier")
        self.assertEqual(JOBS["configuration"]["needs"], ["tier", "project_guards"])
        job = JOBS["Migrate"]
        self.assertEqual(job["needs"], ["tier", "project_guards", "configuration"])
        self.assertEqual(job["if"], "inputs.operation == 'migrate'")
        for bound in (job, JOBS["configuration"]):
            self.assertEqual(bound["environment"], "${{ needs.tier.outputs.name }}")
        checkout = next(s for s in job["steps"] if s.get("with", {}).get("path") == "migration-release")
        self.assertEqual(checkout["with"]["ref"], "${{ env.RELEASE_SHA }}")
        self.assertEqual(job["env"]["RELEASE_SHA"], "${{ needs.configuration.outputs.release_sha }}")
        gates = ["target", "build", "auth", "verify", "backup", "migrate"]
        self.assertEqual([s["id"] for s in job["steps"] if s.get("id") in gates], gates)
        for gate in gates:
            self.assertNotIn("continue-on-error", step("Migrate", gate))
            self.assertNotIn("if", step("Migrate", gate))


if __name__ == "__main__":
    unittest.main()
