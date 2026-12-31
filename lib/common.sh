# shellcheck shell=bash
# Output, checks and small helpers.

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_RED=$'\033[31m' C_GREEN=$'\033[32m' C_YELLOW=$'\033[33m' C_BOLD=$'\033[1m' C_OFF=$'\033[0m'
else
  C_RED='' C_GREEN='' C_YELLOW='' C_BOLD='' C_OFF=''
fi

info() { printf '%s\n' "$*"; }
step() { printf '%s==>%s %s\n' "$C_BOLD" "$C_OFF" "$*"; }
ok()   { printf '%s✓%s %s\n' "$C_GREEN" "$C_OFF" "$*"; }
warn() { printf '%s!%s %s\n' "$C_YELLOW" "$C_OFF" "$*" >&2; }
fail() { printf '%s✗%s %s\n' "$C_RED" "$C_OFF" "$*" >&2; }
die()  { fail "$*"; exit 1; }

confirm() { # confirm QUESTION; true with --yes, false without a terminal
  [ "${ASSUME_YES:-0}" = 1 ] && return 0
  [ -t 0 ] || { fail "$1 Re-run with --yes to confirm."; return 1; }
  local answer
  printf '%s [y/N] ' "$1"
  read -r answer
  case "$answer" in y|Y|yes) return 0 ;; *) return 1 ;; esac
}

need_tools() {
  local missing=0
  command -v orb >/dev/null || { fail "OrbStack is missing: brew install orbstack"; missing=1; }
  command -v gh  >/dev/null || { fail "GitHub CLI is missing: brew install gh"; missing=1; }
  command -v jq  >/dev/null || { fail "jq is missing: brew install jq"; missing=1; }
  [ "$missing" = 0 ] || exit 1
}

need_auth() {
  gh auth status --hostname github.com >/dev/null 2>&1 \
    || die "GitHub CLI is not signed in. Run: gh auth login"
}
