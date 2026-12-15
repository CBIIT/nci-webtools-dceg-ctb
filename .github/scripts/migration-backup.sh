#!/usr/bin/env bash
set -euo pipefail

if [[ ! "$INSTANCE" =~ ^([a-z0-9.-]+):[a-z0-9-]+:([a-z0-9-]+)$ ]]; then
  echo 'Expected one Cloud SQL connection name.' >&2
  exit 1
fi
target=(--project="${BASH_REMATCH[1]}" --instance="${BASH_REMATCH[2]}")
description="pre-migrate $GITHUB_REPOSITORY $GITHUB_RUN_ID/$GITHUB_RUN_ATTEMPT (${GITHUB_SHA:0:7})"
printf 'description=%s\n' "$description" >> "$GITHUB_OUTPUT"

gcloud sql backups create "${target[@]}" --description="$description"
rows=$(gcloud sql backups list "${target[@]}" --filter="description='$description'" \
  --limit=2 --format='value(id,status,description)')
IFS=$'\t' read -r id status actual <<< "$rows"
if [[ "$rows" == *$'\n'* || ! "$id" =~ ^[0-9]+$ || "$status" != SUCCESSFUL || "$actual" != "$description" ]]; then
  echo 'No unique successful backup could be verified for this instance and run attempt; refusing to migrate.' >&2
  exit 1
fi
printf 'id=%s\n' "$id" >> "$GITHUB_OUTPUT"
