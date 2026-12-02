# isb-cgc-ctb
Chernobyl Tissue Bank

### Run Django Migrations (dev only, NCIATWP-11038)

Once the workflow is on `main`, open **Actions > Run Django Migrations > Run
workflow**. Other environments are not supported. CTB stays online; no Cloud
Run job, downtime, or GitHub Actions variables are needed.

| Prompt | What to select |
| --- | --- |
| Use workflow from | `main` |
| Target GitHub environment | `dev` (the only option) |
| Check settings only, or perform the migration | `check-configuration` for a check only; `migrate` to back up and migrate |

1. Run `check-configuration` first. The summary lists missing or empty secret
   names. This operation does not authenticate to Google Cloud, connect to the
   database, or create a backup. A passing check confirms presence, not access.
2. When ready, choose `migrate` and click **Run workflow**. The workflow builds
   the migration image from the reviewed Django 5.2 release in
   [PR #15](https://github.com/CBIIT/nci-webtools-dceg-ctb/pull/15). Before
   backup, it checks that both projects match `GCP_DEV_PROJECT_ID` and that Django
   uses the expected MySQL socket. The schema comes from `DATABASE_NAME` in the
   dev `ENV_FILE` secret; there is no prompt or default. The workflow stops if
   the name is missing, empty, invalid, or differs from Django's configured
   database or the live connection's `SELECT DATABASE()`.
3. The workflow requires one `SUCCESSFUL` Cloud SQL backup ID for this run
   attempt before it runs `migrate --noinput`, `migrate --check`, and
   `showmigrations`. Check the Actions summary for the release commit, backup ID,
   and migration result.

| Required secrets | Purpose |
| --- | --- |
| `PROJECT_ID`, `WORKLOAD_IDENTITY_PROVIDER`, `SERVICE_ACCOUNT` | Dev app project and credentials for the GitHub runner |
| `CLOUD_SQL_INSTANCES`, `ENV_FILE` | One approved `project:region:instance` and the matching CTB runtime configuration |
| `GCP_DEV_PROJECT_ID` | Independent repository secret identifying the allowed dev app and SQL project |

Before the workflow is registered, list secret names without reading values:

```bash
gh secret list --repo CBIIT/nci-webtools-dceg-ctb --env dev --json name --jq '.[].name'
gh secret list --repo CBIIT/nci-webtools-dceg-ctb --json name --jq '.[] | select(.name == "GCP_DEV_PROJECT_ID") | .name'
```

Restrict allowed refs and configure reviewers on the `dev` environment. The
dispatcher needs permission to create and list backups in the SQL-owning project.
The workflow and migration release are checked out separately; update the release
pin before using this workflow for a different upgrade.

**If a step fails, do not automatically retry or restore.** Inspect the run
summary, backup ID, and database first. Concurrent writes can conflict with the
migration, and MySQL can retain partially applied schema changes. An in-place
restore rewinds **every schema on the instance**, losing writes made after the
backup's recovery point.
