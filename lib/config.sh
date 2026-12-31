# shellcheck shell=bash
# Local state. Contains no credentials; those stay with the GitHub CLI.

CONFIG_DIR=${CI_RUNNER_CONFIG_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/ci-runner}
CONFIG_FILE=$CONFIG_DIR/config.json
DEFAULT_LABEL=local-ci
DEFAULT_CLOUD=ubuntu-latest

config_init() {
  [ -f "$CONFIG_FILE" ] && return
  mkdir -p "$CONFIG_DIR"
  chmod 700 "$CONFIG_DIR"
  printf '{"version":1,"settings":{},"targets":[]}\n' | jq . > "$CONFIG_FILE"
}

config_get() { # config_get JQ_FILTER [jq args]
  local filter=$1; shift
  [ -f "$CONFIG_FILE" ] || return 0
  jq -r "$@" "$filter" "$CONFIG_FILE"
}

config_edit() { # config_edit JQ_FILTER [jq args]
  local filter=$1 tmp; shift
  config_init
  tmp=$(mktemp "$CONFIG_FILE.XXXXXX")
  if jq "$@" "$filter" "$CONFIG_FILE" > "$tmp"; then
    mv "$tmp" "$CONFIG_FILE"
  else
    rm -f "$tmp"
    die "Cannot update $CONFIG_FILE"
  fi
}

# Two commands changing the state or switching at once would undo each other.
config_lock() {
  mkdir -p "$CONFIG_DIR"
  local lock=$CONFIG_DIR/lock pid
  if ! mkdir "$lock" 2>/dev/null; then
    pid=$(cat "$lock/pid" 2>/dev/null || true)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      die "Another ci-runner command is running (pid $pid)."
    fi
    rm -rf "$lock"
    mkdir "$lock" || die "Cannot lock $CONFIG_DIR"
  fi
  echo $$ > "$lock/pid"
  # shellcheck disable=SC2064
  trap "rm -rf '$lock'" EXIT
}

# A target is written "owner/repo" or "org:name".
target_names()  { config_get '.targets[].name'; }
target_exists() { [ -n "$(config_get '.targets[] | select(.name == $n) | .name' --arg n "$1")" ]; }
target_get()    { config_get '.targets[] | select(.name == $n) | .[$f] // ""' --arg n "$1" --arg f "$2"; }
target_set() {
  config_edit '(.targets[] | select(.name == $n) | .[$f]) = $v' --arg n "$1" --arg f "$2" --arg v "$3"
}

target_parse() { # normalises a name; fails if it is not valid
  local name=${1#https://github.com/}
  name=${name%.git}
  case "$name" in
    org:*) [[ ${name#org:} =~ ^[A-Za-z0-9-]+$ ]] || return 1 ;;
    *)     [[ $name =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$ ]] || return 1 ;;
  esac
  printf '%s\n' "$name" | tr '[:upper:]' '[:lower:]'
}

target_id() { # short, unique and valid as a host name
  local slug hash
  slug=$(printf '%s' "$1" | tr -c 'a-z0-9' '-' | cut -c1-30)
  hash=$(printf '%s' "$1" | shasum | cut -c1-6)
  printf '%s-%s\n' "${slug%-}" "$hash"
}
