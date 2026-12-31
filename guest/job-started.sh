#!/usr/bin/env bash
# Runs before every job (ACTIONS_RUNNER_HOOK_JOB_STARTED). A failure fails the job.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)

# Code from forks is not trusted, and this machine survives between jobs.
case "${GITHUB_EVENT_NAME:-}" in
  pull_request*|workflow_run)
    # An unreadable event or a deleted fork counts as untrusted.
    head_repo=$(jq -r '(.pull_request.head.repo // .workflow_run.head_repository).full_name // "unknown"' \
      "$GITHUB_EVENT_PATH") || head_repo=unknown
    if [ "$head_repo" != "$GITHUB_REPOSITORY" ]; then
      echo "::error::The local runner does not run events from forks (source: $head_repo)."
      exit 1
    fi
    ;;
esac

"$here/clean.sh" job
"$here/clean.sh" workspace
