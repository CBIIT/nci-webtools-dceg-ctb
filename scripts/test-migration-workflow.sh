#!/usr/bin/env bash
set -eu

cd "$(dirname "$0")/.."
printf '%s\n' 'Offline CTB migration scenarios (no cloud credentials, Docker or database needed).'
for tool in python3 ruby; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    printf 'Missing required command: %s\n' "$tool" >&2
    exit 1
  fi
done

if ! ruby -rminitest -e 'puts "Ruby #{RUBY_VERSION}; Minitest #{Minitest::VERSION}"'; then
  printf '%s\n' 'Local rehearsal requires Minitest for the ruby on PATH. The migration workflow does not use Ruby.' >&2
  exit 1
fi

status=0
printf '\n%s\n' '1. Cloud Run execution discovery, GitHub ownership and cancellation'
python3 -B .github/tests/test_cleanup_executions.py -b -v || status=1
printf '\n%s\n' '2. Workflow configuration, writer drain, backup, migration and release'
ruby .github/tests/migration_gates_test.rb --verbose || status=1

if [ "$status" -ne 0 ]; then
  printf '\n%s\n' 'FAILED: see the named scenarios above.' >&2
else
  printf '\n%s\n' 'PASS: both offline suites passed.'
fi
exit "$status"
