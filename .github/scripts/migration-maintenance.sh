#!/usr/bin/env bash
set -euo pipefail

case "$1" in enter|leave) ;; *) echo 'Expected enter or leave.' >&2; exit 1 ;; esac
gcloud run jobs execute "$MAINTENANCE_JOB" --project="$APP_PROJECT" --region="$MAINTENANCE_REGION" \
  --args="$1,$INSTANCE,$DATABASE,$GITHUB_REPOSITORY/$GITHUB_RUN_ID/$GITHUB_RUN_ATTEMPT" --wait --quiet
