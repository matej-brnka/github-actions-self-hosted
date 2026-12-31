#!/usr/bin/env bash
# Remove this machine's runner from GitHub. Runs as the runner user.
# The removal token is read from stdin.
set -euo pipefail
IFS= read -r ACTIONS_RUNNER_INPUT_TOKEN
export ACTIONS_RUNNER_INPUT_TOKEN
cd /opt/actions-runner
if [ -f .service ]; then
  sudo ./svc.sh stop >/dev/null || true
  sudo ./svc.sh uninstall >/dev/null || true
fi
if [ -f .runner ]; then ./config.sh remove; fi
