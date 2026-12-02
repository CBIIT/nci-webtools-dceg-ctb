# isb-cgc-ctb
Chernobyl Tissue Bank

### Run Django Migrations (GitHub Actions)

**Check configuration without running a migration.** Once the workflow is on
the default branch, go to **Actions > Run Django Migrations > Run workflow**.
Choose the environment and leave **operation** set to `check-configuration`.
The summary lists every missing or empty GitHub setting by name. This mode does
not check out code, obtain cloud credentials, contact the controller or database,
or create a backup. A passing check proves presence, not correctness or access.

**Dev (NCIATWP-11038):** CTB stays online. No Cloud Run Job, controller image,
region, or maintenance switch is needed. The workflow builds its migration
image locally from the pinned Django 5.2 release merged in
[PR #15](https://github.com/CBIIT/nci-webtools-dceg-ctb/pull/15), not from
the running website or the older Django release on `main`.

1. In **Run workflow**, the **MySQL schema (use ctb for dev)** field is editable
   and defaults to `ctb`. Leave it at `ctb` for dev; no GitHub Actions variables are needed.
   The workflow reuses the existing deployment secrets and the repository's
   `GCP_DEV_PROJECT_ID`; both the app and SQL projects must match the latter.
2. Select `dev` and run `check-configuration` first. Once ready, select a reviewed
   ref containing this workflow and explicitly choose `migrate`. The runner checks
   the configured MySQL socket and the connected schema, creates a fresh backup
   in the SQL-owning project, and records the unique `SUCCESSFUL` ID for this
   attempt before running `migrate --noinput` and `migrate --check`.
3. If any step fails, stop and inspect the Actions summary, backup ID and migration
   log. There is **no automatic restore or retry**. Concurrent authentication writes
   can conflict with the migration, and MySQL can retain partially applied schema
   changes. Restoring an instance backup would rewind **every schema**, including
   writes made after its recovery point.

| Required GitHub settings | What they identify |
|---|---|
| Secrets `PROJECT_ID`, `WORKLOAD_IDENTITY_PROVIDER`, `SERVICE_ACCOUNT` | Dev or other selected app project, federation provider, and dispatcher identity |
| Secrets `CLOUD_SQL_INSTANCES`, `ENV_FILE` | **One** approved `project:region:instance` and the matching CTB runtime config; never print the file |
| Variable `MIGRATION_DATABASE` (non-dev only) | The entered schema must match this approved value. In every tier, the workflow also verifies the schema against CTB's configuration and the connected database before backup. |
| Secret `GCP_DEV_PROJECT_ID` (dev only) | Existing independent dev project reference, checked before authentication |
| Variable `MIGRATION_REGION` (non-dev only) | Region of the Cloud Run Job `ctb-db-migration-job-id` in the selected environment's app project |

**Non-dev controller setup (skip for dev).** The workflow uses the same
`MIGRATION_JOB` name in each controller-backed tier; no GitHub
job-name variable is needed. From the checkout on a signed-in laptop or in
Cloud Shell, discover the project, controller region, attached SQL project and
instance, and schema in one read-only command:

```bash
bash scripts/discover-migration-settings.sh
```

Check the printed `APP_PROJECT`: it defaults to the active gcloud project, not
necessarily dev. Use `--project PROJECT_ID` to select another tier. When the
schema is only in the packaged `.env`, pass `--env-file /path/to/approved.env`
or confirm the schema from the on-instance list. The script never sources the
file, prints passwords, writes GitHub settings, or executes a Cloud Run Job.
It reports incomplete discovery rather than guessing an undeployed job's region.

**If the job does not exist yet**, the cloud owner can prepare its creation
command from the same script. Select the tier's app project in Cloud Shell, then run:

```bash
bash scripts/discover-migration-settings.sh --prepare-job
```

No shell variables or GitHub settings need to be set first. The script prints
the app project and fixed job name, checks for an existing job in any region,
and gathers the following inputs. It does **not** ask for the schema, open the
database, run `migration_controller.py`, or create anything.

| Create input | How the helper obtains it |
|---|---|
| `REGION` | Proposes the region in the serving app's Cloud SQL connection and checks that Cloud Run supports it. The owner must confirm the deployment region; use `--region` if a different location is approved. |
| `IMAGE_BY_DIGEST` | Looks for exactly one image tagged `ctb-migration-approved` in the app project's standard Artifact Registry Docker repositories. Uses the immutable `sha256` digest, never `latest`. The release owner can instead pass an approved full digest URI with `--image`, including from a shared registry project. |
| `WRITER_CONTROL_PATH` | Reads the `ctb_writer_control` **Artifact Registry version annotation** from that exact digest, not a local file or an arbitrary image tag. The release team records the tested absolute path when packaging the executable that stops, checks, and resumes CTB writes. |
| `CONTROLLER_SA` | Checks that `ctb-migration-controller@<app-project>.iam.gserviceaccount.com` exists and is enabled, or verifies a different dedicated account supplied with `--runtime-account`. Never substitute GitHub's dispatcher or the App Engine web identity. |

These are **discovery conventions**, not resources this PR has deployed or new
GitHub variables. Restrict promotion and version-annotation writes to the
release owners. A tag or path is not a security attestation. If the controller
and site adapter have not been built and released, or IAM has not provided the
dedicated identity, the script reports what's missing instead of guessing.
Read errors or partial inventories also stop it. Once the inputs are complete,
confirm them to **print** a fully substituted `gcloud run jobs create` command.
Review the adapter's required network, secret bindings, and IAM separately
before using it; discovery does not verify image contents, access or fencing.
The workflow, not this setup script, executes the deployed job later.

Before the workflow is registered, check the `dev` environment's secret names
and the repository's dev project secret without reading their values:

```bash
gh secret list --repo CBIIT/nci-webtools-dceg-ctb --env dev --json name --jq '.[].name'
gh secret list --repo CBIIT/nci-webtools-dceg-ctb --json name --jq '.[] | select(.name == "GCP_DEV_PROJECT_ID") | .name'
```

The workflow presence check sees the effective GitHub contexts, including eligible organization
settings. It cannot inspect `ENV_FILE` contents, prove IAM permissions, or
confirm the controller's executable is installed.

For **operation: `migrate`**, the same configuration check must pass first.
Restrict allowed refs and configure environment reviewers. For **non-dev**,
select **a reviewed ref containing both this workflow and the intended
Django/dependency migrations**. Its migration image comes from that commit.
For **dev**, the workflow and pinned application release are checked out
separately; the summary identifies both commits. Update the reviewed release
pin in the workflow before using the dev path for a different upgrade.
The runner checks the actual database and socket before backup in either mode.
Its dispatcher needs backup create/list access in the **SQL-owning project**.

#### Non-dev controller handshake

GitHub executes the designated Cloud Run Job with `gcloud run jobs execute
--wait`. Every call carries the same connection, database, and owner
(`repository/run-id/attempt`). A GitHub concurrency lock only serializes
migration runs; it does not block users.

Before connecting to the database or calling `enter`, the migration lists all
executions of the configured maintenance job. For each nonterminal execution,
it checks the dispatcher identity, target, operation, and GitHub owner against
a completed earlier attempt of this migration workflow. It cancels only those
executions, waits for Cloud Run to report completion with zero running tasks,
and lists again. Unknown owners, active GitHub runs, API errors, or a five-minute
cleanup timeout stop the migration. Completed execution history and the job
definition are not deleted. The dispatcher needs execution list/get/cancel
access on this job and permission to read the cancellation operation status;
GitHub needs Actions read access. Cancelling an execution
does not undo a write block: inspect a previous owner's block before recovery;
the new attempt must not take it over. Check-only runs never perform cleanup.

1. **`enter`** installs a durable block on new CTB writes for this owner. An
   existing block belonging to a different owner is an error.
2. **`drain`** checks immediately, then polls only while **known** work is busy.
   The workflow sends an absolute two-minute deadline so queuing or retrying
   cannot restart the clock. Unknown writers, an unconfirmed block, a failed
   probe or a timeout stops the run **before backup**. There is no fixed sleep.
3. Only a successful drain permits a fresh standard on-demand Cloud SQL backup.
   The workflow verifies a unique `SUCCESSFUL` backup ID for this attempt, then
   runs `migrate --noinput` and checks for pending migrations.
4. **`leave`** releases only this owner's block after success. No failure handler
   reopens access. If a run fails or is cancelled, inspect the owner, backup and
   database before retrying or releasing manually. A restore affects **every
   schema on the instance**; there is no automatic restore.

#### What non-dev environments must deploy in the controller job

Pin a trusted controller image. Set its container `ENTRYPOINT` (or the job's
`command` array) to `["python3", "/app/scripts/migration_controller.py"]`.
Do not put the script path in default `args`: the workflow replaces those on
every call and relies on this job's exit status. Set **`CTB_WRITER_CONTROL`
on the Cloud Run Job**, not in
GitHub, to the absolute path of the environment's approved writer-control
executable. That executable and its permissions are site-specific: this PR
supplies the deadline and decision logic, **not** a production write block.
The workflow does not provision this job. Grant the dispatcher permission
to execute it with overrides and wait for completion.

The executable receives `enter`, `probe` or `leave` followed by the connection,
database and owner as separate arguments. It must validate its allowed target
before acting. `enter` and `leave` must enforce ownership, be safe to repeat
for the same owner, and return nonzero on failure. `leave` must confirm access
has resumed. The block must survive job exit, timeout and cancellation.
`probe` is read-only and returns a fresh JSON
report on stdout; diagnostics go to stderr. Example shape (not a default):

```json
{"connection":"sql-project:region:instance","database":"ctb","owner":"org/repo/42/2","fenced":true,"writers":{"web":"idle","scheduled":"busy","direct":"idle","transactions":"idle"}}
```

`fenced: true` means new writes are prevented from **all** relevant sources.
Return `idle` only after observing that class has drained, `busy` for confirmed
in-flight work, and `unknown` or a nonzero exit if coverage cannot be established.
The controller rejects mismatched targets/owners and missing or unknown states.
CTB's `offline` flag can serve a maintenance page, but `/admin` and staff
superusers bypass it. The daily scheduler does not consult the flag. Account for
requests and jobs between SQL statements, pooled connections, and direct SQL
writers; a quiet process list is not proof. Provably read-only clients need not
be disconnected, though long transactions can delay DDL. Keep the migration
login usable and separate if blocking application logins. Do not shut down a
shared instance or kill unrelated sessions.

#### Run the migration scenarios locally

From the PR checkout, run `bash scripts/test-migration-workflow.sh` with
Python 3.8+ and Ruby with Minitest available. Ruby and Minitest are only for
this local rehearsal; the migration workflow does not invoke them. The script
loads Minitest and prints both versions before it runs either suite. It
prints scenario names and exits nonzero if either suite fails. No credentials,
Docker daemon, Cloud Run Job or database are needed.

The dev scenarios cover target mismatch, backup failures, and online migration
with no controller calls. The non-dev old-drain scenario exercises the cleanup entrypoint: Cloud Run reports an
active `drain`, GitHub confirms the exact previous run and attempt completed,
and the test expects cancellation, terminal confirmation, and a final inventory.
Other scenarios cover empty or ambiguous inventory, an active or unrelated
owner, failed cancellation, and the downstream configuration, drain, backup,
migration and release gates. Cloud Run HTTP responses, GitHub, `gcloud`,
writer controls and Docker are simulated; this does not verify live IAM,
GitHub's hosted timeout enforcement, MySQL migrations or actual writer isolation.
