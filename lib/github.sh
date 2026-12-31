# shellcheck shell=bash
# Everything that talks to GitHub. Uses the GitHub CLI's own authentication.

VARIABLE=CI_RUNNER

gh_path() { # API path of a target
  case "$1" in
    org:*) printf 'orgs/%s\n' "${1#org:}" ;;
    *)     printf 'repos/%s\n' "$1" ;;
  esac
}

gh_url() {
  case "$1" in
    org:*) printf 'https://github.com/%s\n' "${1#org:}" ;;
    *)     printf 'https://github.com/%s\n' "$1" ;;
  esac
}

gh_token() { # gh_token TARGET registration|remove
  gh api -X POST "$(gh_path "$1")/actions/runners/$2-token" --jq .token
}

gh_variable_get() { # prints nothing if the variable does not exist
  local out
  if out=$(gh api "$(gh_path "$1")/actions/variables/$VARIABLE" --jq .value 2>&1); then
    printf '%s\n' "$out"
  else
    case "$out" in *"HTTP 404"*) return 0 ;; *) printf '%s\n' "$out" >&2; return 1 ;; esac
  fi
}

gh_variable_set() {
  case "$1" in
    org:*) gh variable set "$VARIABLE" --org "${1#org:}" --visibility private --body "$2" >/dev/null ;;
    *)     gh variable set "$VARIABLE" --repo "$1" --body "$2" >/dev/null ;;
  esac
}

gh_runner() { # prints "id status busy version", or nothing if not registered
  gh api --paginate "$(gh_path "$1")/actions/runners?per_page=100" \
    --jq ".runners[] | select(.name == \"$2\") | \"\(.id) \(.status) \(.busy) \(.version // \"-\")\""
}

gh_wait_online() { # gh_wait_online TARGET RUNNER [SECONDS]
  local deadline=$((SECONDS + ${3:-90})) state
  while :; do
    state=$(gh_runner "$1" "$2") || return 1
    case "$state" in *" online "*) return 0 ;; esac
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 2
  done
}

# Active runs that use the local label, one per line: "id status name".
# A run without any job yet also counts, because it may still get a local one.
gh_local_runs() { # gh_local_runs REPO LABEL
  local status id run_status name jobs
  for status in in_progress queued; do
    gh api "repos/$1/actions/runs?status=$status&per_page=100" \
      --jq '.workflow_runs[] | "\(.id) \(.status) \(.name)"' || return 1
  done | sort -u | while read -r id run_status name; do
    jobs=$(gh api --paginate "repos/$1/actions/runs/$id/jobs?per_page=100" \
      --jq '.jobs[] | .labels | join(",")') || exit 1
    if [ -z "$jobs" ] || printf '%s\n' "$jobs" | tr ',' '\n' | grep -qxF "$2"; then
      printf '%s %s %s\n' "$id" "$run_status" "$name"
    fi
  done
}

gh_usage() { # Actions usage of one account in the current month
  local path month year
  year=$(date +%Y) month=$(date +%-m)
  case "$1" in
    org:*) path=organizations/${1#org:} ;;
    *)     path=users/$1 ;;
  esac
  gh api "$path/settings/billing/usage/summary?year=$year&month=$month&product=actions" --jq '
    [.usageItems[]? | select((.unitType | ascii_downcase) | startswith("minute"))]
    | "\(map(.grossQuantity) | add // 0 | round) minutes, \(map(.netAmount) | add // 0 | . * 100 | round / 100) USD billed"' 2>/dev/null
}
