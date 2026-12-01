#!/usr/bin/env bash
# Read-only discovery for a CTB deployment. Compatible with macOS Bash 3.2.
set -euo pipefail

die() { printf 'Error: %s\n' "$*" >&2; exit 1; }
usage() { echo "Usage: bash $0 [--project APP_PROJECT] [--env-file APPROVED_DEPLOYMENT_ENV_FILE | --prepare-job [--region REGION] [--image APPROVED_DIGEST_URI] [--runtime-account DEDICATED_EMAIL]]"; }
project=
env_file=
prepare=no
region=
image=
account=
while (($#)); do
  case "$1" in
    --project|--env-file|--region|--image|--runtime-account)
      [[ $# -ge 2 && -n "$2" ]] || die "$1 requires a value"
      case "$1" in
        --project) project=$2 ;; --env-file) env_file=$2 ;; --region) region=$2 ;;
        --image) image=$2 ;; --runtime-account) account=$2 ;;
      esac
      shift 2 ;;
    --prepare-job) prepare=yes; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die "Unknown argument: $1" ;;
  esac
done
[[ -z $region$image$account || $prepare == yes ]] || die '--region, --image and --runtime-account are only for preparing a new job.'
[[ -z $env_file || $prepare == no ]] || die 'Job creation does not use or require an env file.'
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

# Global inventories can exit zero with a warning when a region did not respond.
diagnostics=$(mktemp "${TMPDIR:-/tmp}/ctb-discovery.XXXXXXXX")
trap 'rm -f -- "$diagnostics"' EXIT
inventory() {
  local status=0
  CLOUDSDK_CORE_VERBOSITY=warning CLOUDSDK_CORE_USER_OUTPUT_ENABLED=true gcloud "$@" 2>"$diagnostics" || status=$?
  cat "$diagnostics" >&2
  [[ $status == 0 ]] && ! grep -qi 'warning:' "$diagnostics"
}

# The global list exposes name and region. Do not mistake a malformed row for an absent job.
regions=$(inventory run jobs list --project="$project" --format='value(name,region)' |
  awk -F '\t' -v job="$job" 'NF != 2 || !$1 || !$2 { exit 1 } $1 == job { print $2 }' | LC_ALL=C sort -u) ||
  die 'Could not verify the Cloud Run job inventory; no create command is available.'
if [[ -n $regions ]]; then
  if [[ $prepare == yes ]]; then
    printf 'Job %s already exists in %s (region(s): %s). No create command printed; its configuration was not verified.\n' "$job" "$project" "$regions"
    exit 0
  fi
  region=$(select_value 'Cloud Run job region' "$regions" no 'Confirm the approved regional deployment.')
  [[ $region =~ ^[a-z][a-z0-9-]*$ ]] || die 'Invalid Cloud Run job region.'
  printf 'MIGRATION_REGION=%s\n' "$region"
elif [[ $prepare == no ]]; then
  printf 'No region found for %s in %s. Verify the project and job deployment; continuing schema lookup.\n' "$job" "$project" >&2
fi

# Read only releases explicitly promoted for this purpose; never pick a web image or "latest".
find_release() {
  local repos resource format mode location repo base images package digest candidate=
  local marker=ctb-migration-approved
  repos=$(inventory artifacts repositories list --project="$project" --location=all --format='value(name,format,mode)') ||
    { echo 'Cannot read the Artifact Registry repository inventory; check read access.' >&2; return 1; }
  while IFS=$'\t' read -r resource format mode; do
    [[ -n $resource ]] || continue
    [[ -n $format ]] || { echo 'Missing repository format in Artifact Registry inventory.' >&2; return 1; }
    [[ $format == DOCKER ]] || continue
    case "$mode" in ''|STANDARD_REPOSITORY) ;; REMOTE_REPOSITORY|VIRTUAL_REPOSITORY) continue ;;
      *) echo 'Unrecognized Artifact Registry repository mode.' >&2; return 1 ;; esac
    [[ $resource == "projects/$project/"* && ${resource#"projects/$project/"} =~ ^locations/([a-z0-9-]+)/repositories/([a-z0-9._-]+)$ ]] ||
      { echo 'Unexpected Artifact Registry repository identity.' >&2; return 1; }
    location=${BASH_REMATCH[1]}; repo=${BASH_REMATCH[2]}
    base="$location-docker.pkg.dev/$project/$repo"
    images=$(inventory artifacts docker images list "$base" --project="$project" --include-tags \
      --format='value(package,version,tags.list(separator=","))' |
      awk -F '\t' -v tag="$marker" 'NF < 2 || NF > 3 || !$1 || !$2 { exit 1 }
        index("," $3 ",", "," tag ",") { print $1 "\t" $2 }') ||
      { printf 'Cannot read image releases in %s; inventory is incomplete.\n' "$base" >&2; return 1; }
    while IFS=$'\t' read -r package digest; do
      [[ -n $package ]] || continue
      [[ $package == "$base/"* && $package != *@* && $digest =~ ^sha256:[a-f0-9]{64}$ ]] ||
        { echo 'Invalid controller image identity or digest in Artifact Registry.' >&2; return 1; }
      if [[ -n $candidate ]]; then
        printf 'Ambiguous release: both %s and %s@%s have tag %s. Have the release owner identify one release.\n' \
          "$candidate" "$package" "$digest" "$marker" >&2
        return 1
      fi
      candidate="$package@$digest"
    done <<< "$images"
  done <<< "$repos"
  [[ -n $candidate ]] || { printf 'No %s release found in the standard Docker repositories in %s. The release owner must publish/promote the tested controller and writer adapter, or identify its approved digest with --image.\n' "$marker" "$project" >&2; return 1; }
  image=$candidate
}

read_release() {
  local registry='^([a-z0-9-]+)-docker\.pkg\.dev/([a-z0-9][a-z0-9.-]*)/([a-z0-9][a-z0-9._-]*)/'
  local component='[a-z0-9]+([._-]+[a-z0-9]+)*' name digest
  [[ -n $image ]] || find_release || return 1
  [[ $image =~ $registry ]] || { echo 'Expected an approved Artifact Registry digest URI.' >&2; return 1; }
  local base=${BASH_REMATCH[0]} location=${BASH_REMATCH[1]} image_project=${BASH_REMATCH[2]} repo=${BASH_REMATCH[3]}
  name=${image#"$base"}; digest=${name##*@}; name=${name%@*}
  [[ $image == *'@'* && $name =~ ^$component(/$component)*$ && $digest =~ ^sha256:[a-f0-9]{64}$ ]] ||
    { echo 'Expected an immutable controller image digest, not a tag.' >&2; return 1; }
  printf 'IMAGE_BY_DIGEST=%s\n' "$image"
  adapter=$(gcloud artifacts versions describe "$digest" --project="$image_project" --location="$location" \
    --repository="$repo" --package="$name" --format='value(annotations.ctb_writer_control)') ||
    { echo 'Cannot read this controller digest; verify the release exists and check Artifact Registry version read access.' >&2; return 1; }
  [[ $adapter =~ ^/([a-zA-Z0-9._-]+/)*[a-zA-Z0-9._-]+$ && "$adapter/" != *'/../'* && "$adapter/" != *'/./'* ]] ||
    { echo 'The release owner must record the tested absolute executable path as the ctb_writer_control annotation on this digest.' >&2; return 1; }
  printf 'WRITER_CONTROL_PATH=%s\n' "$adapter"
}

if [[ $prepare == yes ]]; then
  incomplete=0
  account=${account:-ctb-migration-controller@$project.iam.gserviceaccount.com}
  [[ $account == *"@$project.iam.gserviceaccount.com" && ${account%@*} =~ ^[a-z][a-z0-9-]+[a-z0-9]$ ]] ||
    die 'Expected a dedicated user-managed runtime account in the app project, not a default or foreign identity.'
  if ! row=$(gcloud iam service-accounts list --project="$project" --filter="email=$account" --format='value(email,disabled)'); then
    echo 'Cannot read the IAM service account inventory; check read access.' >&2; incomplete=1
  elif [[ $row == "$account" || $row == "$account"$'\t' || $row == "$account"$'\t'False || $row == "$account"$'\t'false ]]; then
    printf 'CONTROLLER_SA=%s\n' "$account"
  else
    printf 'No enabled dedicated runtime identity %s was verified. The IAM owner must identify an existing dedicated account (--runtime-account) or provision one; do not substitute the GitHub or web account.\n' "$account" >&2; incomplete=1
  fi
  read_release || incomplete=1
fi

versions=$(gcloud app versions list --project="$project" --service="$service" --hide-no-traffic \
  --format='value(version.id)')
[[ -n $versions ]] || die "No serving CTB versions in $project/$service."
connection=
schema=
missing_schema=no
app_account=
while IFS= read -r version; do
  args=(app versions describe "$version" --service="$service" --project="$project")
  attached=$(gcloud "${args[@]}" --format='value(betaSettings.cloud_sql_instances)')
  [[ $attached =~ ^[a-z0-9.-]+:[a-z0-9-]+:[a-z0-9-]+$ ]] || die "Expected one SQL connection on serving version $version."
  [[ -z $connection || $connection == "$attached" ]] || die 'Serving versions use different SQL instances.'
  connection=$attached
  if [[ $prepare == yes ]]; then
    web_account=$(gcloud "${args[@]}" --format='value(serviceAccount)')
    if [[ -z $web_account ]]; then
      [[ -n $app_account ]] || app_account=$(gcloud app describe --project="$project" --format='value(serviceAccount)')
      web_account=$app_account
    fi
    if [[ -z $web_account ]]; then
      echo 'Cannot identify the serving web identity to rule out reuse as the controller account.' >&2; incomplete=1
    elif [[ ${web_account##*/} == "$account" ]]; then
      echo 'The selected controller identity is already a serving web identity; it must be dedicated.' >&2; incomplete=1
    fi
    continue
  fi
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
if [[ $prepare == yes ]]; then
  sql_location=${connection#*:}; sql_location=${sql_location%%:*}
  region=${region:-$sql_location}
  printf 'Proposed REGION=%s (Cloud SQL: %s; use --region if another deployment region is approved).\n' "$region" "$sql_location"
  available=$(gcloud run regions list --project="$project" --format='value(locationId)') ||
    die 'Cannot read supported Cloud Run regions; check read access.'
  [[ $region =~ ^[a-z][a-z0-9-]*$ ]] && grep -Fxq -- "$region" <<< "$available" ||
    die 'Proposed region is not a listed Cloud Run region. Use --region with an approved supported location.'
  (( incomplete == 0 )) || die 'Job inputs are incomplete. No create command printed; nothing was deployed.'
  printf 'Confirm this region, trusted release/digest and adapter, and that this account is dedicated (not the GitHub dispatcher). Type yes to print the command only: ' >&2
  IFS= read -r answer && [[ $answer == yes ]] || die 'Inputs not confirmed; no create command printed.'
  printf 'Review any adapter-specific network and secret bindings before deployment. Nothing has been created or executed.\n'
  printf 'gcloud run jobs create %q --project=%q --region=%q --image=%q --service-account=%q' "$job" "$project" "$region" "$image" "$account"
  printf ' --command=python3,/app/scripts/migration_controller.py --set-env-vars=CTB_WRITER_CONTROL=%q --tasks=1 --parallelism=1 --max-retries=0\n' "$adapter"
  exit 0
fi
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
