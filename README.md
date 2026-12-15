# isb-cgc-ctb
Chernobyl Tissue Bank

### Run Django Migrations (NCIATWP-11038)

Run **Actions > Run Django Migrations > Run workflow** in the repository that
deploys the tier. Select one existing GitHub environment and the dispatch ref
below. The workflow builds the selected application commit, not the current
tip of a branch. No release-SHA variable is needed.

| Where | Tier | Workflow ref for a migration write |
| --- | --- | --- |
| Upstream | `dev`, `qa` | Protected deployed branch named for the tier or ending in `_dev` / `_qa` for that tier |
| Managed deployment fork | `stage`, `prod` | Protected default branch; supply the app's release tag and deployment run ID as inputs |

**Stage and prod:** Deploy the app with **Build and Deploy (CBIIT)** from a
normal release tag, selecting `stage` or `prod`. Then dispatch **Run Django
Migrations** from the managed repo's default branch. Select the same
environment, set `release_tag` to that tag, and set `deploy_run_id` to the number
after `/actions/runs/` in the successful deployment URL. The workflow verifies
that the run deployed the same tag and commit to the selected environment,
then builds from that commit. It does not check what is currently serving:
use the deployment still live in that environment and block newer deployments
during the migration window. If the release cannot run against the current
schema, coordinate a compatible rollout with the DBA before promoting it.

**First QA migration only:** The [recorded QA deployment](https://github.com/CBIIT/nci-webtools-dceg-ctb/actions/runs/47389577374)
predates the migration workflow. After merge, select `main`, `qa`, and
`check-configuration`. For this release only, the workflow uses the app commit
from that successful GitHub deployment and the backup helper from `main`.
At dispatch, the exception requires that run to still be the latest upstream
app workflow run (including dev runs) and successful. It never substitutes the
`main` application code. If this check fails, deploy a release containing the
workflow and helper and dispatch from its protected ref. Do not retag an
already deployed release.

**Required settings.** The [migration environment variable inventory](docs/migration-environment-variables.md)
lists each setting's scope, purpose, and whether it was reused, newly required, or is no longer read.
It includes the [`gh` and `gcloud` lookups for dev and QA](docs/migration-environment-variables.md#how-we-found-the-dev-and-qa-values)
and [how to verify the stage and prod project IDs](docs/migration-environment-variables.md#how-to-verify-the-stage-and-prod-values).
QA reuses the same five environment secrets as deployment:
`PROJECT_ID`, `CLOUD_SQL_INSTANCES` (one `project:region:instance`), `ENV_FILE`,
`SERVICE_ACCOUNT`, and `WORKLOAD_IDENTITY_PROVIDER`. The deployment account's
write access must be limited to QA; the workflow no longer reads its two repository project
variables or same-named secrets. There is nothing to create, move, or delete.
Other tiers reuse the same five environment secret names but retain their
independent repository approvals: `GCP_DEV_PROJECT_ID` for both dev projects,
`GCP_STAGE_APP_PROJECT_ID` and `GCP_STAGE_SQL_PROJECT_ID` for stage, and
`GCP_PROD_APP_PROJECT_ID` and `GCP_PROD_SQL_PROJECT_ID` for prod. Do not
derive these approvals from the targets under test. Keep deployment credentials
scoped to each environment, with no repository or organization fallbacks.
The runner needs federation, SQL connection and backup create/list access;
the database account needs migration privileges.

**Ref protection.** Install `.github/workflows/migrate.yml` and
`.github/scripts/migration-backup.sh` on the default branch and on any other
refs used to dispatch migrations. Stage and prod release tags do not need
either file or tag protection; the migrations run from the default branch.
The fork flag selects eligible tiers; cloud federation
must trust the **actual deployment repository and environment**, not just any
fork with an environment of that name. Repository owners must protect write
refs (including the default branch for stage, prod, and the first QA write), restrict
who can update them, and configure environment reviewers and allowed refs.
The `stage` and `prod` environments must allow both the default branch for
migration and the release tags used for app deployment. A settings check can
run on an unprotected workflow ref; a migration cannot. The workflow does not
change repository protections.

1. Select the target tier and run `check-configuration` (default). The
   workflow verifies the environment exists before binding a job to it.
   The summary reports missing settings by name or shows the selected app
   commit. Compare it with the successful deployment before writing. The check
   does not verify cloud IAM, contact MySQL, or create a backup.
2. **Dev only** may stay online. For **QA, stage, or prod**, obtain an approved
   maintenance window and a responsible operator/DBA. Before dispatch, block
   new writes and deployments, stop web, scheduled/cron, worker and external or
   direct database writers, and verify in-flight transactions have drained.
   Keep them stopped through approvals, any queue wait, backup, migration and
   verification. No maintenance controller is provisioned: the workflow
   neither stops writers nor proves they are idle. Its concurrency lock only
   serializes migration jobs in this repository. If the window or writer
   hold cannot be maintained, do not proceed.
3. Explicitly select `migrate`. For QA/stage/prod, confirm the deployed
   release, window, and writer hold for **this dispatch**. For the QA upgrade,
   verify `axes.0009_add_session_hash` is pending; if it is already recorded as
   applied but `session_hash` is absent, stop and investigate drift with the DBA.
   The workflow checks the MySQL socket and schema before backup. The schema
   comes from `DATABASE_NAME` in the tier's `ENV_FILE`, using the release's
   pinned `django-dotenv==1.4.2` parser; it must match both Django settings and
   the live `SELECT DATABASE()`.
   There is no operator-entered schema or project.
4. The workflow must create and find exactly one `SUCCESSFUL` on-demand backup
   on the target instance for this run and attempt before `migrate --noinput`.
   Confirm the built SHA, backup ID, `migrate --check`, and `showmigrations`
   results in the summary before releasing the writer hold.

**On failure, do not automatically retry, restore, or resume writers.** Inspect
the summary, backup ID and actual database state with the DBA first. MySQL may
retain partial schema changes. Restoring in place rewinds **every schema on
the instance** and loses writes after the backup's recovery point. A higher-tier
retry requires a new dispatch and a fresh window/writer confirmation, not
**Re-run jobs**.

For offline regression tests, run `python -m unittest discover -s .github/tests -v`
with Python 3.12, `PyYAML` and `django-dotenv` from `requirements.txt`. The tests
use local fixtures, not GitHub, cloud credentials, Docker, or a database.
