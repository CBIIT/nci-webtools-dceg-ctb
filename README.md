# isb-cgc-ctb
Chernobyl Tissue Bank

### Run Django Migrations (NCIATWP-11038)

Run **Actions > Run Django Migrations > Run workflow** in the repository that
deploys the tier. Use its protected **default branch** for the workflow, not an
application release branch. The migration image is built from a separate commit
in that same repository:

| Repository / environment | Approved migration source | Independent project guards |
| --- | --- | --- |
| `CBIIT/nci-webtools-dceg-ctb` / `dev` | `c5470653fb356f668941fac7af106f3f9a574e64` | Repository secret `GCP_DEV_PROJECT_ID` for both app and SQL |
| `CBIIT/nci-webtools-dceg-ctb` / `qa` | `b983b281f5aa67ccbe6fea41eeddbd5f4b469055` | Repository Actions variables `GCP_QA_APP_PROJECT_ID` and `GCP_QA_SQL_PROJECT_ID` |
| `CBIIT/nci-webtools-dceg-ctb-cbiit-managed` / `stage` | Stage environment variable `MIGRATION_STAGE_RELEASE_SHA` | Repository secrets `GCP_STAGE_APP_PROJECT_ID`, `GCP_STAGE_SQL_PROJECT_ID` |
| `CBIIT/nci-webtools-dceg-ctb-cbiit-managed` / `prod` | Prod environment variable `MIGRATION_PROD_RELEASE_SHA` | Repository secrets `GCP_PROD_APP_PROJECT_ID`, `GCP_PROD_SQL_PROJECT_ID` |

**Maintainer setup.** Install `migrate.yml` and `migration-project-guards.yml`
under `.github/workflows/`, and the backup script under `.github/scripts/`,
on each repository's protected default branch. Require environment reviewers and
allow that branch in the tier's deployment rules alongside its existing approved
deployment refs; do not open the environment to arbitrary refs. Reuse its five
deployment secrets: `PROJECT_ID`, `WORKLOAD_IDENTITY_PROVIDER`,
`SERVICE_ACCOUNT`, `CLOUD_SQL_INSTANCES` (one `project:region:instance`), and
`ENV_FILE`. Keep these five secrets scoped to the tier; do not supply shared
repository or organization fallbacks. Set the separate project guards from
independently approved cloud inventory, **not** from the targets being checked.
If app and SQL are in the same project, approve that ID for both roles.
For QA, use **Settings > Secrets and variables > Actions > Variables >
Repository variables**. Enter the bare App Engine project ID for
`GCP_QA_APP_PROJECT_ID` and the bare Cloud SQL owner project ID for
`GCP_QA_SQL_PROJECT_ID`. No copies are needed on the `qa` environment.
Same-named secrets are ignored. Set both at repository scope; do not supply
organization defaults. The read-only helper receives masked inputs and returns
only SHA-256 fingerprints for exact comparisons. It does not create secrets.
Actions variables are not secret storage; never put credentials in them.
The runner identity needs federation, Cloud
SQL connection access and backup create/list access in the SQL-owning project;
the database account needs the migration privileges.

The managed release variables have **no default**. The release owner must set
each on its own GitHub environment (not at organization or repository scope)
to the full, lowercase, 40-hex commit SHA of the approved application release
actually deployed there. Confirm it against that tier's successful deployment
record. Do not use a branch, tag, workflow commit, or the other tier's release
as a substitute. When the deployed release changes, review and update the
corresponding pin or variable before migrating.

1. Select the target environment and run `check-configuration` (default).
   The shared form lists all four tiers; in the managed repo select `stage` or
   `prod`, not the `dev` default. Only the repository/tier pairs above are
   allowed. The workflow reads the GitHub environment list **before** binding
   a job to the environment.
   The environment-bound check reports missing settings by name and checks the
   release SHA format. Compare the SHA in its summary to the deployment record.
   This check does not authenticate to Google Cloud, verify what is deployed,
   connect to the database, or create a backup.
2. **Dev only** may stay online. For **QA, stage, or prod**, obtain an approved
   maintenance window and a responsible operator/DBA. Before dispatch, block
   new writes and deployments, stop web, scheduled/cron, worker and external or
   direct database writers, and verify in-flight transactions have drained.
   Keep them stopped through approvals, any queue wait, backup, migration and
   verification. No maintenance controller is provisioned: the workflow
   neither stops writers nor proves they are idle. Its concurrency lock only
   serializes migration jobs in this repository. If the window or writer
   hold cannot be maintained, do not proceed.
3. Explicitly select `migrate`. For QA/stage/prod, check the window/writer
   confirmation for **this dispatch**; approvers must reconfirm the hold and
   release before authorizing the write job. The workflow verifies the app and
   SQL projects independently, builds only the selected Git commit, then checks
   the MySQL socket and schema. The schema comes only from `DATABASE_NAME` in
   the selected tier's `ENV_FILE`, using the release's pinned `django-dotenv==1.4.2`
   parser; it must match both Django settings and the live `SELECT DATABASE()`.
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
