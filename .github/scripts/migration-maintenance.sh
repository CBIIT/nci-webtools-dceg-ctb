#!/usr/bin/env bash
set -euo pipefail

args="$1,$INSTANCE,$DATABASE,$GITHUB_REPOSITORY/$GITHUB_RUN_ID/$GITHUB_RUN_ATTEMPT"
options=(--tasks=1)
case "$1" in
  enter|leave) ;;
  drain)
    # Pass one absolute deadline: queuing or retrying the remote task must not reset its budget.
    now=$(date +%s)
    args+=",$((now + 120))"
    options+=(--task-timeout=120s)
    ;;
  *) echo 'Expected enter, drain or leave.' >&2; exit 1 ;;
esac
gcloud run jobs execute "$MAINTENANCE_JOB" --project="$APP_PROJECT" --region="$MAINTENANCE_REGION" \
  "${options[@]}" --args="$args" --wait --quiet
