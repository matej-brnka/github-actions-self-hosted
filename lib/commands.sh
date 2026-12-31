# shellcheck shell=bash
# One function per command.

cmd_install() {
  local key
  while [ $# -gt 0 ]; do
    case "$1" in
      --cpus|--memory|--disk)
        key=${1#--}
        [ $# -ge 2 ] || die "$1 needs a value"
        config_edit '.settings[$k] = $v' --arg k "$key" --arg v "$2"
        shift 2 ;;
      *) die "Unknown option: $1" ;;
    esac
  done
  [ "$(uname -s)" = Darwin ] || die "ci-runner runs on macOS."
  case "$(uname -m)" in arm64|x86_64) ;; *) die "Unsupported architecture: $(uname -m)" ;; esac
  need_auth
  config_lock
  config_init
  orb start >/dev/null 2>&1 || true
  [ "$(orb status 2>/dev/null)" = Running ] || die "OrbStack is not running. Open it once and try again."

  if [ -z "$(machine_state "$BASE_MACHINE")" ]; then
    step "Creating the isolated Ubuntu 24.04 machine"
    base_create || die "Cannot create the Linux machine."
  fi
  machine_start "$BASE_MACHINE"
  step "Installing the GitHub Actions Runner and build tools (a few minutes the first time)"
  local log=$CONFIG_DIR/install.log
  machine_provision "$BASE_MACHINE" > "$log" 2>&1 || {
    tail -20 "$log" >&2
    die "Provisioning failed. Full log: $log"
  }
  machine_stop "$BASE_MACHINE"
  step "Starting the Docker gateway on OrbStack's engine"
  gateway_start || die "Cannot start the Docker gateway."
  ok "Installed. Next: ci-runner add owner/repo"
}

# --- targets ---------------------------------------------------------------

# Fills TARGETS from arguments: names, --all, or the obvious single choice.
select_targets() {
  TARGETS=()
  local arg name
  for arg in "$@"; do
    if [ "$arg" = --all ]; then
      while IFS= read -r name; do TARGETS+=("$name"); done < <(target_names)
      [ ${#TARGETS[@]} -gt 0 ] || die "No repositories are managed yet. Use: ci-runner add owner/repo"
      return
    fi
    name=$(target_parse "$arg") || die "Not a repository: $arg (expected owner/repo or org:name)"
    target_exists "$name" || die "$name is not managed. Use: ci-runner add $name"
    TARGETS+=("$name")
  done
  [ ${#TARGETS[@]} -eq 0 ] || return 0

  name=$(git remote get-url origin 2>/dev/null | sed -E 's#^(git@github.com:|ssh://git@github.com/)##' || true)
  if [ -n "$name" ] && name=$(target_parse "$name") && target_exists "$name"; then
    TARGETS=("$name")
  elif [ "$(target_names | grep -c .)" = 1 ]; then
    TARGETS=("$(target_names)")
  else
    die "Which repository? Give owner/repo or --all."
  fi
}

check_repo() { # check_repo REPO ALLOW_PUBLIC
  local facts private admin archived
  facts=$(gh api "repos/$1" --jq '"\(.private) \(.permissions.admin) \(.archived)"') \
    || { fail "$1: not found or not accessible"; return 1; }
  read -r private admin archived <<< "$facts"
  [ "$admin" = true ] || { fail "$1: you need admin access"; return 1; }
  [ "$archived" = false ] || { fail "$1: the repository is archived"; return 1; }
  if [ "$private" != true ] && [ "$2" != true ]; then
    fail "$1 is public. Anyone could try to run code on your Mac through a pull request."
    info "  Public repositories have free GitHub-hosted runners. To continue anyway: ci-runner add $1 --allow-public" >&2
    return 1
  fi
}

check_org() {
  local plan
  plan=$(gh api "orgs/$1" --jq '.plan.name // ""') || { fail "$1: organization not found"; return 1; }
  case "$plan" in
    "")   fail "$1: you must be an owner and allow access: gh auth refresh -s admin:org"; return 1 ;;
    free) fail "$1 is on GitHub Free, where organization variables do not reach private repositories."
          info "  Add its repositories one by one: ci-runner add $1/REPO" >&2
          return 1 ;;
  esac
}

check_target() {
  case "$1" in
    org:*) check_org "${1#org:}" ;;
    *)     check_repo "$1" "$(target_get "$1" allow_public)" ;;
  esac
}

# Makes sure the target's machine runs and its runner is registered and online.
# GitHub deletes runners that have been offline for two weeks, which is normal
# here, so a missing registration is simply created again.
bring_online() {
  local target=$1 machine runner label state token
  machine=$(target_get "$target" machine)
  runner=$(target_get "$target" runner)
  label=$(target_get "$target" label)
  if [ -z "$(machine_state "$machine")" ]; then
    [ -n "$(machine_state "$BASE_MACHINE")" ] || { fail "Not installed. Run: ci-runner install"; return 1; }
    machine_stop "$BASE_MACHINE" || return 1
    orb clone "$BASE_MACHINE" "$machine" >/dev/null || return 1
  fi
  gateway_start || { fail "$target: cannot start the Docker gateway"; return 1; }
  machine_start "$machine" || { fail "$target: cannot start the Linux machine"; return 1; }
  machine_wait_docker "$machine" || { fail "$target: Docker is not reachable from the machine"; return 1; }

  state=$(gh_runner "$target" "$runner") || { fail "$target: cannot read runners from GitHub"; return 1; }
  if [ -z "$state" ] || ! machine_runner "$machine" test -f /opt/actions-runner/.service; then
    token=$(gh_token "$target" registration) || { fail "$target: cannot get a registration token"; return 1; }
    printf '%s\n' "$token" | machine_runner "$machine" /opt/ci-runner/register.sh \
      "$(gh_url "$target")" "$runner" "$label" "$machine" >/dev/null \
      || { fail "$target: runner registration failed"; return 1; }
  fi
  gh_wait_online "$target" "$runner" || { fail "$target: the runner did not come online"; return 1; }
  target_set "$target" registration registered
}

runner_busy() {
  local state
  state=$(gh_runner "$1" "$(target_get "$1" runner)") || return 0  # unknown counts as busy
  case "$state" in *" true "*) return 0 ;; *) return 1 ;; esac
}

cmd_add() {
  local target='' allow_public=false label=$DEFAULT_LABEL cloud=$DEFAULT_CLOUD id current
  while [ $# -gt 0 ]; do
    case "$1" in
      --allow-public) allow_public=true; shift ;;
      --label)        [ $# -ge 2 ] || die "$1 needs a value"; label=$2; shift 2 ;;
      --cloud-runner) [ $# -ge 2 ] || die "$1 needs a value"; cloud=$2; shift 2 ;;
      -*) die "Unknown option: $1" ;;
      *)  target=$(target_parse "$1") || die "Not a repository: $1 (expected owner/repo or org:name)"; shift ;;
    esac
  done
  [ -n "$target" ] || die "Usage: ci-runner add owner/repo | org:name"
  [[ $label =~ ^[A-Za-z0-9._-]+$ && $cloud =~ ^[A-Za-z0-9._-]+$ ]] || die "Invalid label"
  [ "$label" != "$cloud" ] || die "The local label and the cloud runner must differ"
  need_auth
  config_lock
  case "$target" in
    org:*) check_org "${target#org:}" || exit 1 ;;
    *)     check_repo "$target" "$allow_public" || exit 1 ;;
  esac
  if ! target_exists "$target"; then
    id=$(target_id "$target")
    config_edit '.targets += [{name: $n, owner: ($n | ltrimstr("org:") | split("/")[0]), repo: ($n | split("/")[1] // ""),
        runner: $m, machine: $m, label: $l,
        cloud_runner: $c, allow_public: $p, mode: "cloud", registration: "pending"}]' \
      --arg n "$target" --arg m "ci-runner-$id" --arg l "$label" --arg c "$cloud" --arg p "$allow_public"
  elif [ "$allow_public" = true ]; then
    target_set "$target" allow_public true
  fi
  step "Preparing a Linux machine and registering the runner for $target"
  bring_online "$target" || die "$target was not added completely. Fix the problem and run the same command again."
  current=$(gh_variable_get "$target") || die "$target: cannot read variable $VARIABLE"
  if [ "$current" = "$(target_get "$target" label)" ]; then
    target_set "$target" mode local
    ok "$target is registered and already uses the local runner."
  else
    machine_stop "$(target_get "$target" machine)"
    ok "$target is registered and still uses GitHub-hosted runners."
    info "  In its workflows use:  runs-on: \${{ vars.$VARIABLE || '$DEFAULT_CLOUD' }}"
    info "  Then switch with:      ci-runner local $target"
  fi
}

cmd_remove() {
  local force=0 args=()
  while [ $# -gt 0 ]; do
    case "$1" in --force) force=1 ;; *) args+=("$1") ;; esac
    shift
  done
  [ ${#args[@]} -eq 1 ] && [ "${args[0]}" != --all ] || die "Usage: ci-runner remove owner/repo | org:name [--force]"
  select_targets "${args[0]}"
  config_lock
  local target=${TARGETS[0]}
  confirm "Remove the local runner of $target and its Linux machine?" || exit 1
  if [ "$force" = 1 ]; then
    # For repositories that no longer exist or are no longer accessible.
    machine_delete "$(target_get "$target" machine)" || exit 1
    config_edit 'del(.targets[] | select(.name == $n))' --arg n "$target"
    ok "$target removed from this Mac."
    warn "GitHub was not contacted: check the runner and $VARIABLE in the repository settings."
    return
  fi
  need_auth
  remove_target "$target" || exit 1
}

remove_target() {
  local target=$1 machine runner current token state
  machine=$(target_get "$target" machine)
  runner=$(target_get "$target" runner)
  if runner_busy "$target"; then
    fail "$target: a job is running or GitHub is unreachable. Switch with 'ci-runner cloud $target' first."
    return 1
  fi
  current=$(gh_variable_get "$target") || { fail "$target: cannot read $VARIABLE"; return 1; }
  if [ "$current" = "$(target_get "$target" label)" ]; then
    set_mode "$target" cloud || return 1
  fi
  if [ -n "$(machine_state "$machine")" ] && machine_start "$machine"; then
    if token=$(gh_token "$target" remove); then
      printf '%s\n' "$token" | machine_runner "$machine" /opt/ci-runner/unregister.sh >/dev/null 2>&1 || true
    fi
  fi
  state=$(gh_runner "$target" "$runner") || return 1
  if [ -n "$state" ]; then  # the machine could not do it itself
    gh api -X DELETE "$(gh_path "$target")/actions/runners/${state%% *}" >/dev/null \
      || { fail "$target: cannot remove the runner from GitHub"; return 1; }
  fi
  machine_delete "$machine" || { fail "$target: cannot delete machine $machine"; return 1; }
  config_edit 'del(.targets[] | select(.name == $n))' --arg n "$target"
  ok "$target removed. $VARIABLE stays set to a GitHub-hosted runner."
}

cmd_list() {
  if [ -z "$(target_names)" ]; then
    info "No repositories are managed yet. Use: ci-runner add owner/repo"
    return
  fi
  { printf 'TARGET\tMODE\tLABEL\tCLOUD RUNNER\tREGISTRATION\tMACHINE\n'
    config_get '.targets[] | [.name, .mode, .label, .cloud_runner, .registration, .machine] | @tsv'
  } | column -t -s $'\t'
}

# --- switching -------------------------------------------------------------

set_mode() { # set_mode TARGET local|cloud: sets the variable and reads it back
  local target=$1 value actual
  if [ "$2" = local ]; then value=$(target_get "$target" label); else value=$(target_get "$target" cloud_runner); fi
  gh_variable_set "$target" "$value" || { fail "$target: cannot set $VARIABLE"; return 1; }
  actual=$(gh_variable_get "$target") || actual='unknown'
  if [ "$actual" != "$value" ]; then
    fail "$target: $VARIABLE is '$actual', expected '$value'"
    return 1
  fi
  target_set "$target" mode "$2"
}

cmd_local() {
  select_targets "$@"
  need_auth
  config_lock
  local target failed=0
  for target in "${TARGETS[@]}"; do
    step "$target → local"
    if check_target "$target" && bring_online "$target" && set_mode "$target" local; then
      ok "$target: new jobs run on this Mac"
    else
      failed=1
      report_mode "$target"
    fi
  done
  if [ "$failed" = 1 ]; then
    die "Some repositories were not switched. Fix the problem and run the command again."
  fi
}

report_mode() {
  local value
  if value=$(gh_variable_get "$1" 2>/dev/null); then
    fail "$1: not switched; $VARIABLE is still '${value:-not set}'"
  else
    fail "$1: not switched; the current value of $VARIABLE is unknown"
  fi
}

cmd_cloud() {
  local args=() timeout=3600 target failed=0 switched=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --timeout) [ $# -ge 2 ] || die "$1 needs seconds"; timeout=$2; shift 2 ;;
      --no-wait) timeout=0; shift ;;
      *) args+=("$1"); shift ;;
    esac
  done
  [[ $timeout =~ ^[0-9]+$ ]] || die "--timeout needs a number of seconds"
  select_targets ${args[@]+"${args[@]}"}
  need_auth
  config_lock
  # All variables first: new jobs stop coming before we wait for old ones.
  for target in "${TARGETS[@]}"; do
    if set_mode "$target" cloud; then
      ok "$target: new jobs run on $(target_get "$target" cloud_runner)"
      switched+=("$target")
    else
      failed=1
      report_mode "$target"
    fi
  done
  for target in ${switched[@]+"${switched[@]}"}; do
    drain "$target" "$timeout" || failed=1
  done
  [ "$failed" = 0 ] || die "Not everything finished. Run the command again to continue."
}

# Waits for work that GitHub already assigned to the local label, then stops
# the machine. GitHub does not move existing jobs to another runner.
drain() {
  local target=$1 deadline=$((SECONDS + $2)) machine runs told=''
  machine=$(target_get "$target" machine)
  [ "$(machine_state "$machine")" = running ] || {
    runs=$(pending_work "$target") || return 1
    [ -z "$runs" ] && return 0
    warn "$target: jobs still wait for the local runner. Run 'ci-runner start $target' or cancel them:"
    printf '%s\n' "$runs" | sed 's/^/    /' >&2
    return 1
  }
  while :; do
    runs=$(pending_work "$target") || { warn "$target: cannot read runs; the runner keeps running"; return 1; }
    if [ -z "$runs" ]; then
      machine_stop "$machine"
      ok "$target: local runner stopped"
      return 0
    fi
    if [ "$runs" != "$told" ]; then
      info "$target: waiting for local work to finish:"
      printf '%s\n' "$runs" | sed 's/^/    /'
      told=$runs
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      warn "$target: work is unfinished, so the local runner keeps running"
      return 1
    fi
    sleep 10
  done
}

pending_work() {
  local state
  case "$1" in
    org:*) ;;
    *) gh_local_runs "$1" "$(target_get "$1" label)" || return 1 ;;
  esac
  # An organization has no list of runs across repositories; only the running job is visible.
  state=$(gh_runner "$1" "$(target_get "$1" runner)") || return 1
  case "$state" in *" true "*) info "job in progress on the runner" ;; esac
}

# --- operation -------------------------------------------------------------

cmd_start() {
  select_targets "$@"
  need_auth
  config_lock
  local target failed=0
  for target in "${TARGETS[@]}"; do
    if check_target "$target" && bring_online "$target"; then ok "$target: runner online"; else failed=1; fi
  done
  return "$failed"
}

cmd_stop() {
  local force=0 args=() target failed=0
  while [ $# -gt 0 ]; do
    case "$1" in --force) force=1 ;; *) args+=("$1") ;; esac
    shift
  done
  select_targets ${args[@]+"${args[@]}"}
  config_lock
  for target in "${TARGETS[@]}"; do
    if [ "$force" = 0 ] && [ "$(machine_state "$(target_get "$target" machine)")" = running ] \
      && runner_busy "$target"; then
      fail "$target: a job is running or GitHub is unreachable. Use --force to stop anyway."
      failed=1
      continue
    fi
    machine_stop "$(target_get "$target" machine)"
    ok "$target: runner stopped"
    if [ "$(target_get "$target" mode)" = local ]; then
      warn "$target is still in local mode: new jobs will wait. Use 'ci-runner cloud $target' to switch."
    fi
  done
  return "$failed"
}

cmd_logs() {
  local follow='' args=()
  while [ $# -gt 0 ]; do
    case "$1" in
      -f|--follow) follow=-f ;;
      --gateway) engine logs --tail 200 "$GATEWAY"; return ;;
      *) args+=("$1") ;;
    esac
    shift
  done
  select_targets ${args[@]+"${args[@]}"}
  local machine
  machine=$(target_get "${TARGETS[0]}" machine)
  [ "$(machine_state "$machine")" = running ] || die "The runner of ${TARGETS[0]} is stopped. Start it with: ci-runner start ${TARGETS[0]}"
  machine_root "$machine" journalctl --no-pager -n 200 $follow -u 'actions.runner.*'
}

cmd_clean() {
  local caches=0 args=() target machine was failed=0
  while [ $# -gt 0 ]; do
    case "$1" in --caches) caches=1 ;; *) args+=("$1") ;; esac
    shift
  done
  select_targets ${args[@]+"${args[@]}"}
  need_auth
  config_lock
  for target in "${TARGETS[@]}"; do
    machine=$(target_get "$target" machine)
    was=$(machine_state "$machine")
    [ -n "$was" ] || { warn "$target: no machine"; continue; }
    if runner_busy "$target"; then
      fail "$target: a job is running or GitHub is unreachable; not cleaned"
      failed=1
      continue
    fi
    gateway_start
    machine_start "$machine"
    # The runner stays off meanwhile, so that no job starts in the middle.
    if machine_root "$machine" systemctl stop 'actions.runner.*' \
      && machine_wait_docker "$machine" \
      && machine_runner "$machine" /opt/ci-runner/clean.sh job \
      && machine_runner "$machine" /opt/ci-runner/clean.sh workspace \
      && { [ "$caches" = 0 ] || machine_runner "$machine" /opt/ci-runner/clean.sh caches; }; then
      ok "$target: cleaned"
    else
      fail "$target: not cleaned completely"
      failed=1
    fi
    if [ "$was" = running ]; then
      machine_root "$machine" systemctl start --all 'actions.runner.*' || failed=1
    else
      machine_stop "$machine"
    fi
  done
  info "Images and build cache are shared with your development and were kept. See: docker system df"
  return "$failed"
}

cmd_update() {
  need_auth
  config_lock
  if [ -d "$ROOT/.git" ]; then
    step "Updating ci-runner"
    git -C "$ROOT" pull --ff-only || die "Cannot update $ROOT. Resolve the git problem and try again."
  fi
  # Continue with the code that was just downloaded.
  rm -rf "$CONFIG_DIR/lock"
  exec "$ROOT/bin/ci-runner" update-machines
}

cmd_update_machines() { # internal: second half of `update`
  config_lock
  local target machine was log=$CONFIG_DIR/install.log failed=0
  gateway_start || die "Cannot start the Docker gateway."
  if [ -n "$(machine_state "$BASE_MACHINE")" ]; then
    step "Updating the base machine"
    machine_start "$BASE_MACHINE"
    update_machine "$BASE_MACHINE" > "$log" 2>&1 || { fail "Base machine: see $log"; failed=1; }
    machine_stop "$BASE_MACHINE"
  fi
  while IFS= read -r target; do
    machine=$(target_get "$target" machine)
    was=$(machine_state "$machine")
    [ -n "$was" ] || continue
    if runner_busy "$target"; then
      fail "$target: a job is running or GitHub is unreachable; not updated"
      failed=1
      continue
    fi
    step "Updating the machine of $target"
    machine_start "$machine"
    update_machine "$machine" >> "$log" 2>&1 < /dev/null || { fail "$target: see $log"; failed=1; }
    [ "$was" = running ] || machine_stop "$machine"
  done < <(target_names)
  [ "$failed" = 0 ] || die "Not everything was updated."
  ok "Updated. The GitHub Actions Runner itself updates automatically when it connects."
}

update_machine() {
  machine_provision "$1" \
    && machine_root "$1" sh -c 'DEBIAN_FRONTEND=noninteractive apt-get upgrade -qy'
}

cmd_uninstall() {
  need_auth
  config_lock
  confirm "Remove all local runners, their Linux machines and the configuration?" || exit 1
  local target link
  while IFS= read -r target; do
    [ -z "$target" ] || remove_target "$target" < /dev/null \
      || die "Uninstall stopped, because $target could not be removed. Nothing else was deleted."
  done < <(target_names)
  gateway_remove
  [ -z "$(machine_state "$BASE_MACHINE")" ] || machine_delete "$BASE_MACHINE"
  rm -rf "$CONFIG_DIR"
  link=$(command -v ci-runner || true)
  if [ -L "$link" ] && [ "$(readlink "$link")" = "$ROOT/bin/ci-runner" ]; then rm "$link"; fi
  ok "Uninstalled. You can delete $ROOT. OrbStack, gh and Docker images were kept."
}

# --- status and diagnosis --------------------------------------------------

cmd_status() {
  need_auth
  local target machine state value mode runner runs usage account
  info "${C_BOLD}Environment${C_OFF}"
  info "  OrbStack     $(orb status 2>/dev/null || echo unavailable)"
  info "  Docker       engine $(engine version -f '{{.Server.Version}}' 2>/dev/null || echo unavailable), gateway $(gateway_state | grep . || echo missing)"
  info "  Disk         $(df -h "$HOME" | awk 'NR==2 {print $4 " free of " $2}')"
  while IFS= read -r target; do
    [ -n "$target" ] || continue
    machine=$(target_get "$target" machine)
    state=$(machine_state "$machine")
    info ""
    info "${C_BOLD}$target${C_OFF}"
    if value=$(gh_variable_get "$target" 2>/dev/null); then
      if [ "$value" = "$(target_get "$target" label)" ]; then mode=local; else mode=cloud; fi
      info "  Mode         $mode ($VARIABLE=${value:-not set})"
    else
      mode=unknown
      warn "  cannot read $VARIABLE from GitHub"
    fi
    info "  Machine      ${state:-missing}"
    if runner=$(gh_runner "$target" "$(target_get "$target" runner)" 2>/dev/null); then
      if [ -n "$runner" ]; then
        # shellcheck disable=SC2086 # fields: id status busy version
        set -- $runner
        info "  Runner       $2, $([ "$3" = true ] && echo busy || echo idle), version $4"
      else
        info "  Runner       not registered (created again by 'ci-runner local')"
      fi
    else
      runner=''
      warn "  cannot read runners from GitHub"
    fi
    case "$target" in org:*) ;; *)
      if runs=$(gh_local_runs "$target" "$(target_get "$target" label)" 2>/dev/null); then
        info "  Local runs   ${runs:-none}"
      fi ;;
    esac
    case "$mode/$runner" in
      local/*" online "*|cloud/*|unknown/*) ;;
      *) warn "  local mode, but the runner is not online: jobs will wait. Run: ci-runner start $target" ;;
    esac
    if [ "$mode" != unknown ] && [ "$mode" != "$(target_get "$target" mode)" ]; then
      warn "  $VARIABLE was changed outside ci-runner"
    fi
  done < <(target_names)

  info ""
  info "${C_BOLD}GitHub Actions usage this month${C_OFF}"
  account=$(gh api user --jq .login 2>/dev/null) || account=''
  if [ -n "$account" ] && usage=$(gh_usage "$account"); then
    info "  $account: $usage"
  else
    info "  not available. To allow it: gh auth refresh -h github.com -s user"
  fi
  while IFS= read -r target; do
    case "$target" in org:*) info "  $target: $(gh_usage "$target" || echo "not available")" ;; esac
  done < <(target_names)
}

cmd_doctor() {
  local problems=0 target machine value
  check() { # check DESCRIPTION HINT COMMAND...
    local what=$1 hint=$2; shift 2
    if "$@" >/dev/null 2>&1 < /dev/null; then ok "$what"; else fail "$what — $hint"; problems=$((problems + 1)); fi
  }
  check "GitHub CLI signed in" "gh auth login" gh auth status --hostname github.com
  check "OrbStack running" "open OrbStack" test "$(orb status 2>/dev/null)" = Running
  check "Docker engine of OrbStack reachable" "open OrbStack" engine version
  check "Base machine present" "ci-runner install" test -n "$(machine_state "$BASE_MACHINE")"
  check "Docker gateway running" "ci-runner install" test "$(gateway_state)" = running
  check "At least 10 GB free disk space" "ci-runner clean --caches, docker system df" \
    test "$(df -g "$HOME" | awk 'NR==2 {print $4}')" -ge 10
  while IFS= read -r target; do
    [ -n "$target" ] || continue
    machine=$(target_get "$target" machine)
    info ""
    info "${C_BOLD}$target${C_OFF}"
    check "Repository allowed" "see the message of 'ci-runner local $target'" check_target "$target"
    check "Machine is isolated from macOS" "ci-runner remove $target, then add it again" \
      test "$(orb config get "machine.$machine.isolated" 2>/dev/null)" = true
    case "$target" in org:*) ;; *)
      doctor_forks "$target" || problems=$((problems + 1))
      doctor_workflows "$target" ;;
    esac
    value=$(gh_variable_get "$target" 2>/dev/null) || value=unknown
    if [ "$value" = "$(target_get "$target" label)" ]; then
      check "Runner online" "ci-runner start $target" gh_wait_online "$target" "$(target_get "$target" runner)" 0
      check "Docker works in the machine" "ci-runner logs --gateway" \
        machine_runner "$machine" docker version
    else
      ok "Cloud mode; the local runner may be stopped"
    fi
  done < <(target_names)
  info ""
  [ "$problems" = 0 ] || die "$problems problem(s) found."
  ok "No problems found."
}

doctor_forks() {
  local enabled
  enabled=$(gh api "repos/$1/actions/permissions/fork-pr-workflows-private-repos" \
    --jq .run_workflows_from_fork_pull_requests 2>/dev/null) || return 0  # not available for this repository
  if [ "$enabled" = true ]; then
    fail "Workflows run for fork pull requests — turn it off in Settings › Actions › General"
    return 1
  fi
  ok "Workflows do not run for fork pull requests"
}

doctor_workflows() {
  local path fixed=''
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    if ! gh api -H 'Accept: application/vnd.github.raw' "repos/$1/contents/$path" 2>/dev/null < /dev/null \
      | grep -q "vars\.$VARIABLE"; then
      fixed="$fixed ${path##*/}"
    fi
  done < <(gh api "repos/$1/contents/.github/workflows" \
    --jq '.[] | select(.name | test("\\.ya?ml$")) | .path' 2>/dev/null || true)
  if [ -n "$fixed" ]; then
    warn "Workflows that ignore $VARIABLE and never run locally:$fixed"
  else
    ok "All workflows use $VARIABLE"
  fi
}
