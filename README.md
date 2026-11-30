# isb-cgc-ctb
Chernobyl Tissue Bank

### Run Django Migrations (GitHub Actions)

Select the protected target environment **and the branch or tag containing the intended
Django and dependency migrations**. The image is built from that commit, not from the
running web service. For NCIATWP-11038 use the reviewed upgrade revision, not the
older Django 3.2 release. Restrict allowed refs and configure required reviewers in
the GitHub environment before allowing a shared-tier run.

The workflow uses the deployment's `PROJECT_ID`, WIF credentials, `ENV_FILE` and
**one** `CLOUD_SQL_INSTANCES` connection (`project:region:instance`). Set the
environment variable `MIGRATION_DATABASE` to the approved MySQL schema. The runner
must be able to reach that instance via the proxy. The dispatcher needs backup
create/list access in the **SQL-owning project**, which may differ from the app
project. This workflow uses Cloud SQL's standard on-demand backups.

**Prerequisite for automatic downtime:** provision a CTB-scoped maintenance
controller in the app project and set `MIGRATION_MAINTENANCE_JOB` and
`MIGRATION_MAINTENANCE_REGION` to its Cloud Run Job name and region. No such
controller is installed by this workflow. Grant the dispatcher permission to
execute that job with argument overrides and wait for completion. The contract is:

- `enter <connection> <database> <run-owner>` must validate the approved target,
  prevent new CTB writes, drain in-flight transactions, and cover web requests,
  scheduled jobs and direct writers. Return success only when the block is
  effective and will persist until explicitly released. Refuse an existing block
  owned by another run. A GitHub concurrency group alone does not block users.
- `leave <connection> <database> <run-owner>` must release **only that run's**
  block and wait for access to resume. Both operations must be safe to repeat
  for the same owner. Do not use an instance-wide shutdown or kill unrelated
  clients; the migration connection must remain available.

If the control blocks MySQL logins, the migration must use a separate login
from the application writers (for example via `ENV_FILE` in a dedicated
migration environment). Blocking a shared app/migration login blocks both.

After `enter` succeeds, the workflow creates a fresh instance backup, verifies
exactly one `SUCCESSFUL` backup ID for this attempt, runs `migrate --noinput`
and checks for pending migrations before calling `leave`. If the controller is
missing or a step fails, the workflow does not proceed to the next step. On
failure or cancellation after entering maintenance, **do not assume access has
resumed**. Inspect the controller, backup and database state before any retry
or manual release. MySQL DDL may have partially applied. There is no automatic
restore: a Cloud SQL backup covers **all schemas on the instance**, not just CTB.
For recovery on a shared instance, prefer restoring to a separate instance
rather than overwriting unrelated databases.
