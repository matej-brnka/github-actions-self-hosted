#!/usr/bin/env bash
# Runs after every job, including failed and cancelled ones
# (ACTIONS_RUNNER_HOOK_JOB_COMPLETED). It must not change the job's result.
here=$(cd "$(dirname "$0")" && pwd)
"$here/clean.sh" job || echo "::warning::The local runner could not clean up completely."
exit 0
