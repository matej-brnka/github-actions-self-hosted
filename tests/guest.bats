#!/usr/bin/env bats
# Job hooks, run on their own against a temporary directory tree.

setup() {
  guest=$BATS_TEST_DIRNAME/../guest
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  export PATH="$BATS_TEST_TMPDIR/bin:$PATH"
  printf '#!/bin/sh\nexec "$@"\n' > "$BATS_TEST_TMPDIR/bin/sudo"
  printf '#!/bin/sh\necho "$*" >> "%s/docker"\ncase "$*" in "ps -aq --filter label=ci-runner.machine="?*) echo c1 c2 ;; esac\n' "$BATS_TEST_TMPDIR" \
    > "$BATS_TEST_TMPDIR/bin/docker"
  chmod +x "$BATS_TEST_TMPDIR/bin/"*
  export CI_RUNNER_DIR=$BATS_TEST_TMPDIR/runner CI_RUNNER_HOME=$BATS_TEST_TMPDIR/home
  export CI_RUNNER_SKEL=$BATS_TEST_TMPDIR/skel CI_RUNNER_TOOLS=$BATS_TEST_TMPDIR/tools
  export CI_RUNNER_TMP=$BATS_TEST_TMPDIR/tmp
  mkdir -p "$CI_RUNNER_TMP/left" "$CI_RUNNER_DIR/_work/app/app/src" "$CI_RUNNER_DIR/_work/_temp/x/y" \
    "$CI_RUNNER_HOME/.ssh" "$CI_RUNNER_HOME/.cache/pip" "$CI_RUNNER_SKEL" "$CI_RUNNER_TOOLS"
  touch "$CI_RUNNER_HOME/.npmrc" "$CI_RUNNER_SKEL/.bashrc"
  export GITHUB_REPOSITORY=me/app GITHUB_EVENT_PATH=$BATS_TEST_TMPDIR/event.json
}

event() { export GITHUB_EVENT_NAME=$1; printf '%s' "$2" > "$GITHUB_EVENT_PATH"; }

@test "push and own pull requests are accepted" {
  event push '{}'
  run "$guest/job-started.sh"
  [ "$status" -eq 0 ]
  event pull_request '{"pull_request":{"head":{"repo":{"full_name":"me/app"}}}}'
  run "$guest/job-started.sh"
  [ "$status" -eq 0 ]
}

@test "events from forks are rejected" {
  for name in pull_request pull_request_target pull_request_review; do
    event "$name" '{"pull_request":{"head":{"repo":{"full_name":"evil/app"}}}}'
    run "$guest/job-started.sh"
    [ "$status" -ne 0 ]
  done
  event workflow_run '{"workflow_run":{"head_repository":{"full_name":"evil/app"}}}'
  run "$guest/job-started.sh"
  [ "$status" -ne 0 ]
}

@test "a deleted fork or unreadable event is rejected" {
  event pull_request '{"pull_request":{"head":{"repo":null}}}'
  run "$guest/job-started.sh"
  [ "$status" -ne 0 ]
  event pull_request 'not json'
  run "$guest/job-started.sh"
  [ "$status" -ne 0 ]
}

@test "cleanup removes credentials, containers and checkouts but keeps caches" {
  event push '{}'
  "$guest/job-started.sh"
  [ ! -e "$CI_RUNNER_HOME/.ssh" ]
  [ ! -e "$CI_RUNNER_HOME/.npmrc" ]
  [ -e "$CI_RUNNER_HOME/.bashrc" ]
  [ -d "$CI_RUNNER_TMP" ]
  [ ! -e "$CI_RUNNER_TMP/left" ]
  [ -d "$CI_RUNNER_HOME/.cache/pip" ]
  [ -d "$CI_RUNNER_DIR/_work/app/app" ]
  [ ! -e "$CI_RUNNER_DIR/_work/app/app/src" ]
  [ -d "$CI_RUNNER_DIR/_work/_temp/x/y" ]
  grep -qx "rm -fv c1 c2" "$BATS_TEST_TMPDIR/docker"
}

@test "the completed hook never changes the job result" {
  printf '#!/bin/sh\nexit 1\n' > "$BATS_TEST_TMPDIR/bin/docker"
  printf '#!/bin/sh\n' > "$BATS_TEST_TMPDIR/bin/sleep"
  chmod +x "$BATS_TEST_TMPDIR/bin/sleep"
  run "$guest/job-completed.sh"
  [ "$status" -eq 0 ]
  [[ $output == *"::warning::"* ]]
}

@test "every bulk deletion is limited to this machine's label" {
  "$guest/clean.sh" job
  [ "$(grep -cE '^(ps|network ls|volume ls) .*label=ci-runner.machine=' "$BATS_TEST_TMPDIR/docker")" = 3 ]
  [ "$(grep -cE '^(ps|network ls|volume ls)' "$BATS_TEST_TMPDIR/docker")" = 3 ]
  run grep prune "$BATS_TEST_TMPDIR/docker"
  [ "$status" -eq 1 ]
}
