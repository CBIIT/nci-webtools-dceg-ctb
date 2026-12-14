# CTB Django migration: which GitHub settings do we need?

NCIATWP-11038 | Configuration inventory verified December 11, 2026

**Dev and QA needed no new settings to run the published migration workflow.** It reuses five deployment secrets per tier and reads **no GitHub Actions variables** (`vars.*`). Two QA variable names *were* created during development, but the released workflow does not use them. For stage and prod, there are four additional repository secret names to confirm before enabling migrations.

## What to reuse in each environment

These are **environment secrets**, not entries on the Actions **Variables** tab. In the repository that deploys the tier, look under **Settings > Environments > `dev`, `qa`, `stage`, or `prod` > Environment secrets**. Reuse that environment's own settings; do not copy credentials between tiers.

| Existing deployment secret | How the migration uses it |
|---|---|
| `PROJECT_ID` | App project used for Google Cloud authentication and the target check. Called `APP_PROJECT` inside the migration job. |
| `WORKLOAD_IDENTITY_PROVIDER` | Workload Identity Federation provider used to authenticate the GitHub Actions run to Google Cloud. |
| `SERVICE_ACCOUNT` | Deployment identity: the Google service account GitHub Actions authenticates as through `WORKLOAD_IDENTITY_PROVIDER`. It is not a sixth secret or `APP_SERVICE_ACCOUNT` (the web app's runtime identity). |
| `CLOUD_SQL_INSTANCES` | Exactly one Cloud SQL connection name (`project:region:instance`). Called `INSTANCE`; the proxy and socket check use it, and the backup helper extracts the SQL project and instance from it. |
| `ENV_FILE` | Existing application `.env` contents. Passed as `CTB_CONFIG` and mounted read-only at `/app/.env`. No new database-password or database-name GitHub secret is required. |

All five are confirmed as environment secrets in **dev and QA**, created in **July 2024**, before the migration work. The managed stage/prod deployment workflow references the same five names. GitHub did not permit a direct listing of the managed repository's environment or repository secrets (HTTP 403), so their current scope, presence and creation dates there are **not independently verified**.

The workflow explicitly reads `DATABASE_NAME` **inside** `ENV_FILE` and compares it with Django's database name and `SELECT DATABASE()`. It also verifies that Django uses MySQL and the socket for `INSTANCE`. The deployed QA application's normal database settings use `DATABASE_ENGINE`, `DATABASE_HOST`, `DATABASE_NAME`, `DATABASE_USER` and `DATABASE_PASSWORD`. These are application settings, not five additional GitHub settings to create. `VPC`, `SUBNET` and `APP_SERVICE_ACCOUNT` are referenced by app deployment, **not** by `migrate.yml`.

## What is additional for each tier?

The extra names below are **repository Actions secrets**: **Settings > Secrets and variables > Actions > Secrets > Repository secrets**. The project approval step runs *before* a GitHub environment is selected for the credentialed jobs. Environment secrets or plain Actions variables with the same names are not substitutes.

| Tier and repository | Additional secret names read by the migration | Existing or new? |
|---|---|---|
| **Dev** (`CBIIT/nci-webtools-dceg-ctb`) | `GCP_DEV_PROJECT_ID` | **Reused.** Created June 6, 2024. The same independent approval is used for both the dev app project and SQL project. |
| **QA** (`CBIIT/nci-webtools-dceg-ctb`) | **None** | **Nothing to create.** QA uses the five existing environment secrets and relies on `SERVICE_ACCOUNT` having write access only to QA. Secret names alone do not prove that IAM restriction. |
| **Stage** (`CBIIT/nci-webtools-dceg-ctb-cbiit-managed`) | `GCP_STAGE_APP_PROJECT_ID`, `GCP_STAGE_SQL_PROJECT_ID` | **Migration-specific requirements**, not inputs to app deployment. The managed repo admin should reuse them if present and create only those missing. Creation was not confirmed. |
| **Prod** (`CBIIT/nci-webtools-dceg-ctb-cbiit-managed`) | `GCP_PROD_APP_PROJECT_ID`, `GCP_PROD_SQL_PROJECT_ID` | Same as stage, using prod's independently approved app and SQL projects. Creation was not confirmed. |

For stage/prod, verify the approved project IDs against the tier's trusted inventory, **not** by copying the targets from `PROJECT_ID` or `CLOUD_SQL_INSTANCES`. The check is meant to catch an environment pointed at the wrong project. Both secret names are required even if the app and SQL projects are the same.

Having the names configured is not proof of access. `check-configuration` does not connect to Google Cloud or the database. The deployment identity still needs Cloud SQL connection and backup create/list permissions, and the database user needs migration privileges. Those permissions are not environment variables.

## How we found the dev and QA values

**GitHub showed what already existed, not what the secrets contained.** We matched the five names in `deploy.yml` to each environment. These commands print only names and creation dates; nobody needed to look up the contents of `ENV_FILE`, `SERVICE_ACCOUNT`, or `WORKLOAD_IDENTITY_PROVIDER`.

```bash
(
  set -e
  repo=CBIIT/nci-webtools-dceg-ctb
  for endpoint in environments/{dev,qa}/secrets actions/{secrets,variables}; do
    printf '%s:\n' "$endpoint"
    gh api --paginate "repos/$repo/$endpoint" --jq '(.secrets // .variables)[] | [.name, .created_at] | @tsv'
  done
)
```

**Dev:** The [Cloud Shell script](https://github.com/CBIIT/nci-webtools-dceg-ctb/blob/2a475820ae644875a4023fafdb8de5b2335ea8b7/scripts/discover-migration-settings.sh) checked `gcloud config get-value project`. No project was selected, so the operator chose the confirmed dev app project from `gcloud projects list --format='value(projectId)'`. The serving app's SQL attachment identified the SQL project. The [dev migration](https://github.com/CBIIT/nci-webtools-dceg-ctb/actions/runs/47135775595) checked **both** against the existing `GCP_DEV_PROJECT_ID`. `gcloud sql databases list` showed candidate schemas; `DATABASE_NAME` from `ENV_FILE` and `SELECT DATABASE()` confirmed which one CTB used.

**QA:** The App Engine login log gave the app project (`resource.labels.project_id`); the Cloud SQL proxy log gave the SQL project (before the first `:` in `project:region:instance`). In the recorded Cloud Shell run, a local helper found candidates with the command below, matched the login using `gcloud logging read`, and verified the SQL attachment. **Both IDs were the same QA project.** `GCP_QA_APP_PROJECT_ID` and `GCP_QA_SQL_PROJECT_ID` were saved as both repository variables and secrets on December 8, 2026; the [December 9 QA migration](https://github.com/CBIIT/nci-webtools-dceg-ctb/actions/runs/48357371334) used neither.

```bash
gcloud projects list --limit=2 --filter="lifecycleState=ACTIVE AND projectId~'-ctb-qa$'" \
  --format='value(projectId)'
```

## How to verify the stage and prod values

1. Ask Cloud Engineering for the **approved App Engine project ID and Cloud SQL project ID** for each tier from its infrastructure configuration or project inventory. The two IDs may differ. The current Cloud Shell project, a release tag, or the GitHub secrets under test are not independent approval.
2. Select the approved **stage app project** in Cloud Shell and run the [read-only target check](#read-only-cloud-shell-target-check). Repeat with the approved **prod app project**. Both reported IDs must match that tier's inventory. If a lookup fails, the inventory is missing, or a value differs, stop and resolve it with the cloud owner.
3. In `CBIIT/nci-webtools-dceg-ctb-cbiit-managed`, a repository admin can list the settings below without exposing values. Reuse the [five environment secrets](#what-to-reuse-in-each-environment) in each tier. Create only missing **repository** approvals: `GCP_STAGE_APP_PROJECT_ID` and `GCP_STAGE_SQL_PROJECT_ID` for stage; `GCP_PROD_APP_PROJECT_ID` and `GCP_PROD_SQL_PROJECT_ID` for prod. Use the approved IDs, not copied QA values.

```bash
repo=CBIIT/nci-webtools-dceg-ctb-cbiit-managed
gh secret list --repo "$repo" --env stage
gh secret list --repo "$repo" --env prod
gh secret list --repo "$repo"
```

To confirm which account actually deployed a release, match its App Engine version-creation event in Cloud Audit Logs and check `protoPayload.authenticationInfo.principalEmail`. Verify that account's IAM access separately; a successful deploy does not prove tier isolation or Cloud SQL backup access. No credential export, deployment, or migration is needed for discovery.

### Read-only Cloud Shell target check

This uses the same App Engine and Cloud SQL lookups used for QA. It checks every serving `default` version for one identical SQL attachment, then asks Cloud SQL to confirm the full `project:region:instance` name. The prefix is the **SQL** project, not necessarily the app project. Keep the output in the approved operational channel.

```bash
(
  set -e
  app=$(gcloud app describe --format='value(id)')
  : "${app:?No App Engine project identified}"
  versions=$(gcloud app versions list --project="$app" --service=default --hide-no-traffic \
    --format='value(version.id)')
  : "${versions:?No default-service version is serving traffic}"
  target=
  for version in $versions; do
    connection=$(gcloud app versions describe "$version" --project="$app" --service=default \
      --format='value(betaSettings.cloud_sql_instances)')
    if [[ ! $connection =~ ^[a-z0-9.-]+:[a-z0-9-]+:[a-z0-9-]+$ ]]; then
      printf 'Expected one Cloud SQL attachment on serving version %s.\n' "$version" >&2; exit 1
    fi
    if [[ -n $target && $target != "$connection" ]]; then
      echo 'Serving versions use different SQL instances.' >&2; exit 1
    fi
    target=$connection
  done
  sql=${target%%:*}
  actual=$(gcloud sql instances describe "${target##*:}" --project="$sql" --format='value(connectionName)')
  if [[ $actual != "$target" ]]; then
    echo 'Cloud SQL did not confirm the serving attachment.' >&2; exit 1
  fi
  printf 'App project: %s\nSQL project: %s\n' "$app" "$sql"
)
```

## Names in the YAML or logs that nobody needs to create

| Names | Source |
|---|---|
| `environment`, `operation`, `writers_quiesced` | Per-run **dispatch inputs**. They supply `TIER`, `OPERATION` and `WRITERS_QUIESCED`; they are not saved Actions settings. |
| `release_tag`, `deploy_run_id` | Stage/prod **dispatch inputs**. Use the normal release tag and numeric ID of the successful app deployment run for the selected environment. Dispatch from the managed repo's default branch, not from the tag. |
| `TZ`, `CLOUD_SQL_PROXY_VERSION` | Constants defined in the workflow. |
| `GH_TOKEN`, `IS_FORK`, `DEFAULT_BRANCH`, `REF_PROTECTED` | GitHub supplies the job token (`github.token`) and repository/ref metadata. `REF_PROTECTED` reports GitHub's decision; it is not an operator override. |
| `APP_PROJECT`, `INSTANCE`, `CTB_CONFIG` | Job or step aliases of `PROJECT_ID`, `CLOUD_SQL_INSTANCES` and `ENV_FILE`, respectively. |
| `APP`, `SQL`; `ALLOWED_APP_DIGEST`, `ALLOWED_SQL_DIGEST` | Temporary aliases of the non-QA approval secrets and their fingerprints. No separately stored digests. |
| `HAS_PROJECT_ID`, `HAS_WORKLOAD_IDENTITY_PROVIDER`, `HAS_SERVICE_ACCOUNT`, `HAS_CLOUD_SQL_INSTANCES`, `HAS_ENV_FILE` | The workflow computes these true/false presence checks; they do not contain the secrets. |
| `RELEASE_SHA`, `BUILT_SHA` | The workflow selects the app commit and verifies which commit was built. For stage and prod, the release tag must resolve to the commit in the successful deployment run for the selected environment. No per-tier release-SHA setting. |
| `BACKUP_ID`, `BACKUP_DESCRIPTION`, `BACKUP_OUTCOME`, `MIGRATE_OUTCOME`, `VERIFY_OUTCOME` | Results of this run's backup, target check and migration, used in its summary. |
| `GITHUB_REPOSITORY`, `GITHUB_REF`, `GITHUB_SHA`, `GITHUB_ACTOR`, `GITHUB_RUN_ID`, `GITHUB_RUN_ATTEMPT`, `GITHUB_OUTPUT`, `GITHUB_STEP_SUMMARY`, `RUNNER_TEMP` | Built-in runner variables used by the workflow or backup script. |

**Stage/prod status:** As of the inventory date, managed `main` contains the deployment workflow but neither `migrate.yml` nor `migration-backup.sh`. Install both before dispatching stage or prod migrations from the managed repo's protected default branch. Neither tier requires protected release tags. See [Run Django Migrations](../README.md#run-django-migrations-nciatwp-11038) for the release procedure.

**Sources:** [Published migration workflow](https://github.com/CBIIT/nci-webtools-dceg-ctb/blob/8ae2eb0519abeba8ee15d8f3824073b5797f1200/.github/workflows/migrate.yml); [backup helper](https://github.com/CBIIT/nci-webtools-dceg-ctb/blob/8ae2eb0519abeba8ee15d8f3824073b5797f1200/.github/scripts/migration-backup.sh); [dev/QA deployment](https://github.com/CBIIT/nci-webtools-dceg-ctb/blob/8ae2eb0519abeba8ee15d8f3824073b5797f1200/.github/workflows/deploy.yml); [stage/prod deployment](https://github.com/CBIIT/nci-webtools-dceg-ctb-cbiit-managed/blob/adae2e94c85b0aba9c083b73eb5516964a45d71c/.github/workflows/deploy.yaml); [deployed QA database settings](https://github.com/CBIIT/nci-webtools-dceg-ctb/blob/b983b281f5aa67ccbe6fea41eeddbd5f4b469055/ctb/settings.py#L101-L109).
