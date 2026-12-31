#!/usr/bin/env bash
# usage: clean.sh job|workspace|caches
#   job        containers, networks, volumes, and leftovers in the home directory and /tmp
#   workspace  checked out repositories
#   caches     downloaded actions, tools and package caches
set -uo pipefail

runner_dir=${CI_RUNNER_DIR:-/opt/actions-runner}
home=${CI_RUNNER_HOME:-/home/runner}
skel=${CI_RUNNER_SKEL:-/etc/skel}
tmp=${CI_RUNNER_TMP:-/tmp}
tools=${CI_RUNNER_TOOLS:-/opt/hostedtoolcache}
status=0

clean_docker() {
  # The engine is shared with local development. The gateway already hides
  # foreign objects; the explicit filter is a second, independent safeguard.
  local mine
  mine="label=ci-runner.machine=$(hostname)"
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    docker version >/dev/null 2>&1 && break
    sleep 1
  done
  local ids
  ids=$(docker ps -aq --filter "$mine") || { echo "Docker is not available" >&2; return 1; }
  # Word splitting is intended: these are lists of ids.
  # shellcheck disable=SC2086
  [ -z "$ids" ] || docker rm -fv $ids >/dev/null || status=1
  ids=$(docker network ls -q --filter "$mine")
  # shellcheck disable=SC2086
  [ -z "$ids" ] || docker network rm $ids >/dev/null || status=1
  ids=$(docker volume ls -q --filter "$mine")
  # shellcheck disable=SC2086
  [ -z "$ids" ] || docker volume rm -f $ids >/dev/null || status=1
}

clean_home() {
  # Everything but package caches goes: SSH keys, registry logins, .npmrc, ...
  # sudo, because containers and `sudo` steps can leave files owned by root.
  sudo find "$home" -mindepth 1 -maxdepth 1 ! -name .cache ! -name .npm -exec rm -rf {} + || status=1
  cp -R "$skel/." "$home/" || status=1
  sudo find "$tmp" -mindepth 1 -maxdepth 1 ! -name '.*-unix' ! -name 'systemd-private-*' \
    -exec rm -rf {} + || status=1
}

case "${1:-}" in
  job)
    clean_docker || status=1
    clean_home
    ;;
  workspace)
    # _work/<repo>/<repo>; names starting with "_" belong to the runner itself.
    if [ -d "$runner_dir/_work" ]; then
      sudo find "$runner_dir/_work" -mindepth 3 -maxdepth 3 \
        ! -path "$runner_dir/_work/_*" -exec rm -rf {} + || status=1
    fi
    ;;
  caches)
    sudo rm -rf "$home/.cache" "$home/.npm" "$runner_dir/_work/_actions" || status=1
    sudo find "$tools" -mindepth 1 -maxdepth 1 -exec rm -rf {} + || status=1
    ;;
  *)
    echo "usage: clean.sh job|workspace|caches" >&2
    exit 2
    ;;
esac
exit "$status"
