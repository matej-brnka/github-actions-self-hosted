#!/usr/bin/env bash
# Register this machine's runner and install its service. Runs as the runner user.
# usage: register.sh URL NAME LABEL COMPOSE_PROJECT   (registration token on stdin)
set -euo pipefail
url=$1 name=$2 label=$3 project=$4
IFS= read -r ACTIONS_RUNNER_INPUT_TOKEN
export ACTIONS_RUNNER_INPUT_TOKEN   # read by config.sh; keeps the token out of `ps`

cd /opt/actions-runner
if [ -f .service ]; then
  sudo ./svc.sh stop >/dev/null || true
  sudo ./svc.sh uninstall >/dev/null || true
fi
rm -f .runner .credentials .credentials_rsaparams

# Without this, a job would use the checkout's directory name as its Compose
# project and could clash with the same project running in local development.
sed -i '/^COMPOSE_PROJECT_NAME=/d' .env
echo "COMPOSE_PROJECT_NAME=$project" >> .env

./config.sh --unattended --replace --url "$url" --name "$name" --labels "$label"
sudo ./svc.sh install runner >/dev/null
sudo ./svc.sh start >/dev/null
