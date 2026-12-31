#!/usr/bin/env bash
# Provision the base machine. Runs as root inside the Linux machine; safe to re-run.
# usage: provision.sh RUNNER_VERSION RUNNER_SHA256
set -euo pipefail

version=${1:?runner version required}
sha256=${2:?runner checksum required}
runner_dir=/opt/actions-runner
export DEBIAN_FRONTEND=noninteractive

arch=$(dpkg --print-architecture)
case "$arch" in
  arm64) runner_arch=arm64 ;;
  amd64) runner_arch=x64 ;;
  *) echo "unsupported architecture: $arch" >&2; exit 1 ;;
esac
# shellcheck source=/dev/null
. /etc/os-release

# The runner archive downloads while apt works: the two do not depend on each other.
archive=$(mktemp /tmp/actions-runner.XXXXXX)
trap 'rm -f "$archive"' EXIT
download_pid=
if [ ! -x "$runner_dir/config.sh" ]; then
  curl -fsSL --retry 3 -o "$archive" \
    "https://github.com/actions/runner/releases/download/v${version}/actions-runner-linux-${runner_arch}-${version}.tar.gz" &
  download_pid=$!
fi

install -m 0755 -d /etc/apt/keyrings
curl -fsSL --retry 3 https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
curl -fsSL --retry 3 https://cli.github.com/packages/githubcli-archive-keyring.gpg -o /etc/apt/keyrings/githubcli.gpg
chmod a+r /etc/apt/keyrings/*
echo "deb [arch=$arch signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu $VERSION_CODENAME stable" \
  > /etc/apt/sources.list.d/docker.list
echo "deb [arch=$arch signed-by=/etc/apt/keyrings/githubcli.gpg] https://cli.github.com/packages stable main" \
  > /etc/apt/sources.list.d/github-cli.list

apt-get update -q
apt-get install -qy --no-install-recommends \
  ca-certificates curl wget git git-lfs jq unzip zip xz-utils zstd rsync openssh-client gnupg \
  build-essential pkg-config python3 python3-dev python3-pip python3-venv pipx \
  libicu74 libssl3t64 zlib1g libkrb5-3 \
  docker-ce-cli docker-buildx-plugin docker-compose-plugin gh

# Only the Docker client is installed. The engine is OrbStack's, reached through
# sockets that the gateway container creates in this directory.
install -d /opt/ci-runner/run
echo 'L+ /run/docker.sock - - - - /opt/ci-runner/run/docker.sock' > /etc/tmpfiles.d/ci-runner.conf
systemd-tmpfiles --create /etc/tmpfiles.d/ci-runner.conf

# OrbStack keeps /tmp in memory, where the engine cannot see it: bind mounts of
# /tmp/... would silently be empty. Use the disk, as GitHub-hosted runners do.
cat > /etc/systemd/system/ci-runner-tmp.service <<'UNIT'
[Unit]
Description=Keep /tmp on disk
DefaultDependencies=no
Before=sysinit.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/sh -c 'if mountpoint -q /tmp; then umount -l /tmp; fi; chmod 1777 /tmp'

[Install]
WantedBy=sysinit.target
UNIT
cat > /etc/systemd/system/ci-runner-ports.service <<'UNIT'
[Unit]
Description=Forward published container ports to localhost

[Service]
ExecStart=/usr/bin/python3 /opt/ci-runner/port-forwarder.py
Restart=always

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
systemctl enable ci-runner-tmp ci-runner-ports
systemctl restart ci-runner-ports

# setup-python's prebuilt interpreters expect exactly this tool cache path.
install -d -o runner -g runner /opt/hostedtoolcache "$runner_dir"

if [ -n "$download_pid" ]; then
  wait "$download_pid"
  echo "$sha256  $archive" | sha256sum -c -
  tar -xzf "$archive" -C "$runner_dir"
  chown -R runner:runner "$runner_dir"
fi

project=$(grep '^COMPOSE_PROJECT_NAME=' "$runner_dir/.env" 2>/dev/null || true) # set by register.sh
cat > "$runner_dir/.env" <<'ENV'
LANG=C.UTF-8
AGENT_TOOLSDIRECTORY=/opt/hostedtoolcache
RUNNER_TOOL_CACHE=/opt/hostedtoolcache
ACTIONS_RUNNER_HOOK_JOB_STARTED=/opt/ci-runner/job-started.sh
ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/opt/ci-runner/job-completed.sh
ENV
[ -z "$project" ] || echo "$project" >> "$runner_dir/.env"
chown runner:runner "$runner_dir/.env"
echo "provisioned: runner $version, $(docker --version)"
