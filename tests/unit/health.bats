#!/usr/bin/env bats
# `xinit check --health`: the answer for what runs a container, or anything else that only
# reads an exit code. 0 is healthy, 1 is unhealthy.

load helpers

# The time of the tests is 2026-12-23 15:20:00 UTC: a few minutes after the out-of-memory error
# of the log fixture.
setup() {
  use_fixture docker-postgres-tomcat
  use_state
  NOW=1798039200
  export TZ=UTC XINIT_TEST_NOW="$NOW"
  export FAKE_REST_BODY='{"links":[],"version":"17.10.16","syntaxes":[]}'
  DATA="$XINIT_ROOT/usr/local/xwiki/data"
  mkdir -p "$DATA/logs"
  : >"$DATA/logs/xwiki.log"
}

health() { run --separate-stderr "$XINIT" check --health --format json "$@"; }
# expect <healthy: True|False> <reason> [failed checks, separated by spaces]
expect() {
  local got
  got="$(json "d['health']['healthy']") $(json "d['health']['reason']") $(json "' '.join(d['health']['failed'])")"
  [ "$got" = "$1 $2 ${3:-}" ] || { echo "expected '$1 $2 ${3:-}', got '$got'"; return 1; }
}
ran() { json "' '.join(r['check'] for r in d['results'])"; }
of() { json "[r['status'] + ' ' + r['reason'] for r in d['results'] if r['check'] == '$1'][0]"; }

@test "S-CONT-01 health: a healthy XWiki exits 0, and only the checks that count ran" {
  health
  [ "$status" -eq 0 ]
  expect True healthy
  [ "$(ran)" = "process http oom" ]
  # Nothing is written, and systemd is not asked.
  [ ! -e "$XINIT_STATE_DIR" ]
  [ ! -e "$XINIT_RUN_DIR" ]
  [ -z "$(calls systemctl)" ]
}

@test "S-CONT-01 health: the exit code is the same in text" {
  run "$XINIT" check --health
  [ "$status" -eq 0 ]
  FAKE_CURL_EXIT=28 run "$XINIT" check --health
  [ "$status" -eq 1 ]
}

@test "S-CONT-02 health: a JVM that does not answer exits 1" {
  FAKE_CURL_EXIT=28 health
  [ "$status" -eq 1 ]
  expect False failed http
  [ "$(of http)" = "crit timeout" ]
}

@test "S-CONT-02 health: an out-of-memory error since the JVM started exits 1" {
  cp "$FIXTURES/logfile/heap-oom-xwiki-log.txt" "$DATA/logs/xwiki.log"
  health
  [ "$status" -eq 1 ]
  expect False failed oom
}

@test "S-CONT-05 health: a JVM that just started is healthy while it does not answer yet" {
  FAKE_JVM_AGE=60 FAKE_CURL_EXIT=7 health
  [ "$status" -eq 0 ]
  expect True healthy
  [ "$(of http)" = "warn starting" ]
  FAKE_JVM_AGE=60 FAKE_CURL_EXIT=28 health
  [ "$status" -eq 0 ]
  [ "$(of http)" = "warn starting" ]
  # After STARTUP_GRACE it is not.
  FAKE_JVM_AGE=60 FAKE_CURL_EXIT=7 health -o STARTUP_GRACE=30
  [ "$status" -eq 1 ]
  expect False failed http
}

@test "S-CONT-05 health: XWiki that initializes, or waits in its wizard, is healthy" {
  FAKE_CURL_CODE=202 health
  [ "$status" -eq 0 ]
  expect True healthy
  [ "$(of http)" = "warn initializing" ]
  FAKE_CURL_CODE=302 FAKE_CURL_REDIRECT=http://localhost:8080/bin/distribution/XWiki/Distribution health
  [ "$status" -eq 0 ]
  [ "$(of http)" = "warn wizard" ]
}

@test "health: only the checks of ACT_ON count, and none of them means healthy" {
  FAKE_CURL_EXIT=28 health -o ACT_ON=process
  [ "$status" -eq 0 ]
  expect True healthy
  [ "$(ran)" = "process" ]
  FAKE_CURL_EXIT=28 health -o ACT_ON=
  [ "$status" -eq 0 ]
  expect True no-check
  [ "$(ran)" = "" ]
  # A check of ACT_ON that CHECKS leaves out does not run.
  FAKE_CURL_EXIT=28 health -o "CHECKS=process oom"
  [ "$status" -eq 0 ]
  [ "$(ran)" = "process oom" ]
}

@test "health: a check that cannot tell is not a failure" {
  # A sidecar that shares nothing sees no JVM.
  rm -rf "${XINIT_ROOT:?}/usr"
  echo docker-init >"$XINIT_ROOT/proc/1/comm"
  health -o PROFILE=container -o BASE_URL=http://xwiki:8080
  [ "$status" -eq 0 ]
  expect True unknown
  [ "$(of process)" = "unknown no-jvm" ]
  # A failure still is one.
  FAKE_CURL_EXIT=28 health -o PROFILE=container -o BASE_URL=http://xwiki:8080
  [ "$status" -eq 1 ]
  expect False failed http
}

@test "health: without an installation to check, nothing says unhealthy" {
  rm -rf "${XINIT_ROOT:?}/usr"
  echo docker-init >"$XINIT_ROOT/proc/1/comm"
  health
  [ "$status" -eq 0 ]
  expect True unknown
  [ "$(of layout)" = "unknown no-installation" ]
}

@test "health: during a maintenance a failure is told, and the answer is healthy" {
  run "$XINIT" maint on --for 1h
  [ "$status" -eq 0 ]
  FAKE_CURL_EXIT=28 health
  [ "$status" -eq 0 ]
  expect True maintenance http
  # Once it has ended, the failure counts.
  XINIT_TEST_NOW=$((NOW + 3601)) FAKE_CURL_EXIT=28 health
  [ "$status" -eq 1 ]
  expect False failed http
}

@test "health: a maintenance that cannot be read is taken for one, as xinit watch does" {
  mkdir -p "$XINIT_STATE_DIR/default"
  echo "UNTIL=tomorrow" >"$XINIT_STATE_DIR/default/maintenance"
  FAKE_CURL_EXIT=28 health
  [ "$status" -eq 0 ]
  expect True maintenance-unknown http
  # It is not looked at when nothing failed.
  health
  [ "$status" -eq 0 ]
  expect True healthy
}

@test "health: it takes no check, and no format made for something else" {
  run "$XINIT" check --health http
  [ "$status" -eq 64 ]
  run "$XINIT" check --health --format nagios
  [ "$status" -eq 64 ]
  run "$XINIT" check --health --format prom
  [ "$status" -eq 64 ]
}

@test "health: a check of ACT_ON that does not exist is an error, not an answer" {
  health -o ACT_ON=htp
  [ "$status" -eq 3 ]
  health -o CHECKS=htp
  [ "$status" -eq 64 ]
}

@test "health: on a host too, with the unit" {
  use_other_fixture tomcat10-pgsql
  health
  [ "$status" -eq 0 ]
  expect True healthy
  [ "$(ran)" = "process http oom" ]
  FAKE_UNIT_STATE=failed health
  [ "$status" -eq 1 ]
  expect False failed process
}
