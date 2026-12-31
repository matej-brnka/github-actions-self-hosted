# shellcheck shell=bash
# OrbStack machines and the Docker gateway container.

BASE_MACHINE=ci-runner-base
GATEWAY=ci-runner-gateway
GATEWAY_IMAGE=python:3.13-alpine
MACHINE_LABEL=ci-runner.machine

machine_state() { # running, stopped, ..., or nothing if it does not exist
  orb list --format json 2>/dev/null | jq -r --arg m "$1" '.[] | select(.name == $m) | .state'
}

machine_root()   { local m=$1; shift; orb -m "$m" -u root "$@"; }
machine_runner() { local m=$1; shift; orb -m "$m" -u runner "$@"; }

# Always OrbStack's engine, whatever Docker context is currently selected.
engine() { docker --context orbstack "$@"; }

machine_start() {
  [ "$(machine_state "$1")" = running ] || orb start "$1" >/dev/null
}

machine_stop() {
  local state
  state=$(machine_state "$1")
  if [ -n "$state" ] && [ "$state" != stopped ]; then orb stop "$1" >/dev/null; fi
}

machine_push_scripts() {
  # Sent as root, so that jobs' user does not own the hooks.
  COPYFILE_DISABLE=1 tar --no-xattrs -C "$ROOT/guest" -cf - . \
    | machine_root "$1" sh -c 'mkdir -p /opt/ci-runner && tar -xf - --no-same-owner -C /opt/ci-runner'
}

runner_release() { # prints "version sha256" of the latest official runner
  local arch
  case "$(uname -m)" in arm64) arch=arm64 ;; x86_64) arch=x64 ;; *) return 1 ;; esac
  gh api repos/actions/runner/releases/latest --jq "
    (.tag_name | ltrimstr(\"v\")) as \$v
    | .assets[] | select(.name == \"actions-runner-linux-$arch-\(\$v).tar.gz\")
    | \"\(\$v) \(.digest | ltrimstr(\"sha256:\"))\""
}

machine_provision() {
  local release
  release=$(runner_release) && [ -n "$release" ] || { echo "Cannot find the latest GitHub Actions Runner." >&2; return 1; }
  machine_push_scripts "$1" || return 1
  machine_root "$1" /opt/ci-runner/provision.sh "${release% *}" "${release#* }"
}

base_create() {
  local args=()
  local key value
  for key in cpus memory disk; do
    value=$(config_get ".settings.$key // \"\"")
    [ -z "$value" ] || args+=("--$key" "$value")
  done
  orb create --isolated --isolate-network --user runner ${args[@]+"${args[@]}"} \
    ubuntu:noble "$BASE_MACHINE"
}

machine_containers() { engine ps -aq --filter "label=$MACHINE_LABEL=$1"; }

# Removes a machine and what its jobs left on the shared engine.
machine_delete() {
  local ids
  ids=$(machine_containers "$1")
  # shellcheck disable=SC2086 # lists of ids
  [ -z "$ids" ] || engine rm -fv $ids >/dev/null
  ids=$(engine network ls -q --filter "label=$MACHINE_LABEL=$1")
  # shellcheck disable=SC2086
  [ -z "$ids" ] || engine network rm $ids >/dev/null
  ids=$(engine volume ls -q --filter "label=$MACHINE_LABEL=$1")
  # shellcheck disable=SC2086
  [ -z "$ids" ] || engine volume rm $ids >/dev/null
  [ -z "$(machine_state "$1")" ] || orb delete -f "$1" >/dev/null
}

gateway_state() { engine inspect -f '{{.State.Status}}' "$GATEWAY" 2>/dev/null || true; }

# The gateway is recreated when its code changes. It sees machines come and go
# by itself, so there is one container however many repositories are managed.
gateway_start() {
  local version current
  version=$(shasum "$ROOT/gateway/gateway.py" | cut -c1-12)
  current=$(engine inspect -f '{{index .Config.Labels "ci-runner.gateway"}}' "$GATEWAY" 2>/dev/null || true)
  if [ "$current" != "$version" ]; then
    [ -z "$current" ] || engine rm -f "$GATEWAY" >/dev/null
    engine create --name "$GATEWAY" --label "ci-runner.gateway=$version" \
      --restart unless-stopped --network host --log-opt max-size=5m \
      -v /var/run/docker.sock:/var/run/docker.sock \
      -v /mnt/machines:/mnt/machines:rslave \
      "$GATEWAY_IMAGE" python -u /gateway.py >/dev/null
    engine cp -q "$ROOT/gateway/gateway.py" "$GATEWAY:/gateway.py"
  fi
  [ "$(gateway_state)" = running ] || engine start "$GATEWAY" >/dev/null
}

gateway_remove() {
  [ -z "$(gateway_state)" ] || engine rm -f "$GATEWAY" >/dev/null
}

machine_wait_docker() {
  machine_runner "$1" sh -c \
    'for i in $(seq 20); do docker version >/dev/null 2>&1 && exit 0; sleep 1; done; exit 1'
}
