#!/usr/bin/env bash
# Read-only discovery for a CTB deployment. Compatible with macOS Bash 3.2.
set -euo pipefail

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
usage() { echo "Usage: bash $0 [--project APP_PROJECT] [--env-file APPROVED_DEPLOYMENT_ENV_FILE]"; }
project=
env_file=
while (($#)); do
  case "$1" in
    --project|--env-file)
      [[ $# -ge 2 && -n "$2" ]] || die "$1 requires a value"
      if [[ $1 == --project ]]; then project=$2; else env_file=$2; fi
      shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "Unknown argument: $1" ;;
  esac
done
command -v gcloud >/dev/null || die 'Run in Google Cloud Shell or install and sign in to the Google Cloud CLI.'
export CLOUDSDK_CORE_DISABLE_PROMPTS=1
job=ctb-db-migration-job-id
service=default  # app.template.yaml does not override the App Engine service.

# Select only a listed value. A schema candidate is not proof of what CTB uses.
select_value() {
  local label=$1 candidates=$2 confirm=$3 choice
  [[ -n $candidates ]] || die "No $label found."
  if [[ $confirm == no && $candidates != *$'\n'* ]]; then
    printf '%s\n' "$candidates"; return
  fi
  printf 'Available %s:\n%s\n' "$label" "$candidates" >&2
  [[ -t 0 ]] || die "Cannot select $label noninteractively. $4"
  printf 'Enter the confirmed %s (blank to stop): ' "$label" >&2
  IFS= read -r choice && [[ -n $choice ]] || die "No $label confirmed."
  grep -Fxq -- "$choice" <<< "$candidates" || die "Not a listed $label."
  printf '%s\n' "$choice"
}

if [[ -z $project ]]; then
  project=$(gcloud config get-value project)
  if [[ -z $project || $project == '(unset)' ]]; then
    projects=$(gcloud projects list --format='value(projectId)')
    project=$(select_value 'CTB app project' "$projects" yes 'Use --project with the approved project ID.')
  fi
fi
[[ $project =~ ^[a-z0-9][a-z0-9.-]*$ ]] || die 'Invalid app project ID.'
printf 'Looking up CTB in app project %s (use --project to select another tier).\n' "$project" >&2
printf 'APP_PROJECT=%s\nMIGRATION_JOB=%s\n' "$project" "$job"

regions=$(gcloud run jobs list --project="$project" --filter="metadata.name=$job" \
  --format='value(metadata.labels."cloud.googleapis.com/location")' | LC_ALL=C sort -u)
if [[ -n $regions ]]; then
  region=$(select_value 'Cloud Run job region' "$regions" no 'Confirm the approved regional deployment.')
  [[ $region =~ ^[a-z][a-z0-9-]*$ ]] || die 'Invalid Cloud Run job region.'
  printf 'MIGRATION_REGION=%s\n' "$region"
else
  printf 'No region found for %s in %s. Verify the project and job deployment; continuing schema lookup.\n' "$job" "$project" >&2
fi

versions=$(gcloud app versions list --project="$project" --service="$service" --hide-no-traffic \
  --format='value(version.id)')
[[ -n $versions ]] || die "No serving CTB versions in $project/$service."
connection=
schema=
missing_schema=no
while IFS= read -r version; do
  args=(app versions describe "$version" --service="$service" --project="$project")
  attached=$(gcloud "${args[@]}" --format='value(betaSettings.cloud_sql_instances)')
  [[ $attached =~ ^[a-z0-9.-]+:[a-z0-9-]+:[a-z0-9-]+$ ]] || die "Expected one SQL connection on serving version $version."
  [[ -z $connection || $connection == "$attached" ]] || die 'Serving versions use different SQL instances.'
  connection=$attached
  name=$(gcloud "${args[@]}" --format='value(envVariables.DATABASE_NAME)')
  if [[ -n $name ]]; then
    [[ -z $schema || $schema == "$name" ]] || die 'Serving versions specify different schemas.'
    schema=$name
  else
    missing_schema=yes
  fi
done <<< "$versions"
sql_project=${connection%%:*}
instance=${connection##*:}
printf 'CLOUD_SQL_INSTANCES=%s\nSQL_PROJECT=%s\nSQL_INSTANCE=%s\n' "$connection" "$sql_project" "$instance"
engine=$(gcloud sql instances describe "$instance" --project="$sql_project" --format='value(databaseVersion)')
[[ $engine == MYSQL* ]] || die 'The attached instance is not MySQL.'
databases=$(gcloud sql databases list --project="$sql_project" --instance="$instance" --format='value(name)' |
  awk '/^[A-Za-z0-9_-]+$/ && tolower($0) !~ /^(mysql|sys|information_schema|performance_schema)$/')

if [[ -n $env_file ]]; then
  [[ -r $env_file && -f $env_file ]] || die 'Cannot read the supplied deployment env file.'
  # Never source the file or print its other settings. Reject ambiguous assignments.
  configured=$(awk '/^[[:space:]]*(export[[:space:]]+)?DATABASE_NAME[[:space:]]*=/ {
    sub(/^[^=]*=[[:space:]]*/, ""); sub(/[[:space:]]+#.*$/, ""); sub(/[[:space:]]+$/, "");
    if (($0 ~ /^".*"$/) || ($0 ~ /^\047.*\047$/)) $0=substr($0,2,length($0)-2);
    print
  }' "$env_file")
  [[ $configured =~ ^[A-Za-z0-9_-]+$ ]] || die 'Expected exactly one literal DATABASE_NAME in the approved env file.'
  [[ -z $schema || $schema == "$configured" ]] || die 'Approved env file disagrees with the serving configuration.'
  schema=$configured
elif [[ $missing_schema == yes ]]; then
  printf 'DATABASE_NAME is not visible for every serving version. Use --env-file or confirm the schema with the deployment owner; do not guess.\n' >&2
  confirmed=$(select_value 'CTB schema' "$databases" yes 'Supply --env-file from this deployment.')
  [[ -z $schema || $schema == "$confirmed" ]] || die 'Selected schema disagrees with a serving version.'
  schema=$confirmed
fi
[[ $schema =~ ^[A-Za-z0-9_-]+$ ]] && grep -Fxq -- "$schema" <<< "$databases" ||
  die 'Configured schema was not found on the attached MySQL instance.'
printf 'MIGRATION_DATABASE=%s\n' "$schema"
[[ -n $regions ]] || die 'Discovery incomplete: MIGRATION_REGION is unresolved.'
