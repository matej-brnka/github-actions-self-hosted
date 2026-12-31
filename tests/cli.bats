#!/usr/bin/env bats
# The CLI against fake `gh`, `orb` and `docker` commands.

setup() {
  export FAKE=$BATS_TEST_TMPDIR/fake CI_RUNNER_CONFIG_DIR=$BATS_TEST_TMPDIR/config
  mkdir -p "$FAKE/machines"
  echo stopped > "$FAKE/machines/ci-runner-base"
  export PATH="$BATS_TEST_DIRNAME/stubs:$PATH"
  cli="$BATS_TEST_DIRNAME/../bin/ci-runner"
  cd "$BATS_TEST_TMPDIR"
}

field() { jq -r ".targets[$1].$2" "$CI_RUNNER_CONFIG_DIR/config.json"; }

@test "add registers the runner and stays in cloud mode" {
  run "$cli" add Me/App
  [ "$status" -eq 0 ]
  [ "$(field 0 name)" = me/app ]
  [ "$(field 0 owner)" = me ]
  [ "$(field 0 repo)" = app ]
  [ "$(field 0 registration)" = registered ]
  [ "$(cat "$FAKE/machines/$(field 0 machine)")" = stopped ]
  [ ! -e "$FAKE/app.var" ]
}

@test "add can be repeated" {
  "$cli" add me/app
  "$cli" add me/app
  [ "$(jq '.targets | length' "$CI_RUNNER_CONFIG_DIR/config.json")" = 1 ]
}

@test "registration token is passed on stdin only and never stored" {
  "$cli" add me/app
  grep -q TOKEN-SECRET "$FAKE/stdin"
  run grep -r TOKEN-SECRET "$FAKE/calls" "$CI_RUNNER_CONFIG_DIR"
  [ "$status" -eq 1 ]
}

@test "public repositories are refused unless allowed" {
  run "$cli" add me/public
  [ "$status" -ne 0 ]
  [[ $output == *"is public"* ]]
  run "$cli" add me/public --allow-public
  [ "$status" -eq 0 ]
}

@test "organizations on GitHub Free are refused, paid ones accepted" {
  echo free > "$FAKE/org-plan"
  run "$cli" add org:acme
  [ "$status" -ne 0 ]
  [[ $output == *"one by one"* ]]
  echo team > "$FAKE/org-plan"
  run "$cli" add org:acme
  [ "$status" -eq 0 ]
  [ "$(field 0 name)" = org:acme ]
  [ "$(field 0 repo)" = "" ]
}

@test "local and cloud switch the variable and the machine" {
  "$cli" add me/app
  run "$cli" local me/app
  [ "$status" -eq 0 ]
  [ "$(cat "$FAKE/app.var")" = local-ci ]
  [ "$(field 0 mode)" = local ]
  [ "$(cat "$FAKE/machines/$(field 0 machine)")" = running ]
  run "$cli" cloud me/app
  [ "$status" -eq 0 ]
  [ "$(cat "$FAKE/app.var")" = ubuntu-latest ]
  [ "$(cat "$FAKE/machines/$(field 0 machine)")" = stopped ]
}

@test "local registers again when GitHub deleted the runner" {
  "$cli" add me/app
  rm "$FAKE/registered"
  run "$cli" local me/app
  [ "$status" -eq 0 ]
  [ "$(grep -c ' /opt/ci-runner/register.sh' "$FAKE/calls")" = 2 ]
}

@test "one failing repository does not stop the others and is reported" {
  "$cli" add me/one
  "$cli" add me/two
  touch "$FAKE/fail-set-one"
  run "$cli" local --all
  [ "$status" -ne 0 ]
  [[ $output == *"me/one: not switched"* ]]
  [ "$(field 0 mode)" = cloud ]
  [ "$(field 1 mode)" = local ]
  [ "$(cat "$FAKE/two.var")" = local-ci ]
}

@test "cloud keeps the runner while local work is unfinished" {
  "$cli" add me/app
  "$cli" local me/app
  echo "42 in_progress CI" > "$FAKE/runs"
  echo local-ci > "$FAKE/job-labels"
  run "$cli" cloud me/app --no-wait
  [ "$status" -ne 0 ]
  [[ $output == *"42 in_progress CI"* ]]
  [ "$(cat "$FAKE/app.var")" = ubuntu-latest ]
  [ "$(cat "$FAKE/machines/$(field 0 machine)")" = running ]
}

@test "cloud ignores runs that only use GitHub-hosted runners" {
  "$cli" add me/app
  "$cli" local me/app
  echo "42 in_progress CI" > "$FAKE/runs"
  echo ubuntu-latest > "$FAKE/job-labels"
  run "$cli" cloud me/app --no-wait
  [ "$status" -eq 0 ]
}

@test "stop refuses to interrupt a job unless forced" {
  "$cli" add me/app
  "$cli" local me/app
  echo "online true" > "$FAKE/runner-state"
  run "$cli" stop me/app
  [ "$status" -ne 0 ]
  run "$cli" stop me/app --force
  [ "$status" -eq 0 ]
  [ "$(cat "$FAKE/machines/$(field 0 machine)")" = stopped ]
}

@test "remove switches to cloud, then deletes the machine and the record" {
  "$cli" add me/app
  "$cli" local me/app
  machine=$(field 0 machine)
  run "$cli" remove me/app --yes
  [ "$status" -eq 0 ]
  [ "$(cat "$FAKE/app.var")" = ubuntu-latest ]
  [ ! -e "$FAKE/machines/$machine" ]
  [ "$(jq '.targets | length' "$CI_RUNNER_CONFIG_DIR/config.json")" = 0 ]
}

@test "destructive commands need confirmation" {
  "$cli" add me/app
  run "$cli" uninstall < /dev/null
  [ "$status" -ne 0 ]
  [ -e "$FAKE/machines/ci-runner-base" ]
}

@test "uninstall removes everything" {
  "$cli" add me/app
  run "$cli" uninstall --yes
  [ "$status" -eq 0 ]
  [ -z "$(ls "$FAKE/machines")" ]
  [ ! -e "$CI_RUNNER_CONFIG_DIR" ]
}

@test "status warns when the variable was changed elsewhere" {
  "$cli" add me/app
  echo local-ci > "$FAKE/app.var"
  run "$cli" status
  [ "$status" -eq 0 ]
  [[ $output == *"changed outside ci-runner"* ]]
}

@test "ambiguous, unknown and invalid targets are rejected" {
  "$cli" add me/one
  "$cli" add me/two
  run "$cli" local
  [ "$status" -ne 0 ]
  run "$cli" local me/three
  [ "$status" -ne 0 ]
  run "$cli" add 'me/app; rm -rf /'
  [ "$status" -ne 0 ]
}
