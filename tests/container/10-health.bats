#!/usr/bin/env bats
# xinit as the health check of the official image of XWiki: the image of
# container/examples/xwiki-health.Dockerfile, whose HEALTHCHECK is `xinit check --health`.

load helpers

IMAGE="xinit-test/xwiki-health:$XC_PREFIX"
# For how long XWiki that starts is healthy without an answer. The official image answers well
# before that, and the test of a frozen JVM waits for it to be over.
GRACE=120

setup_file() {
  local args
  docker build -q -f "$XC_REPO/container/examples/xwiki-health.Dockerfile" \
    --build-arg "XWIKI_IMAGE=$XC_XWIKI_IMAGE" -t "$IMAGE" "$XC_REPO" >/dev/null
  xc_start_db
  mapfile -t args < <(xc_xwiki_args)
  # Docker asks every 5 seconds, so that the tests see its answer change.
  xc_run "$XC_XWIKI" "${args[@]}" --health-interval 5s -e "XINIT_STARTUP_GRACE=$GRACE" "$IMAGE"
  # No systemd here: a systemctl or a journalctl that xinit would call leaves a trace.
  in_xwiki sh -c 'for c in systemctl journalctl; do
    printf "#!/bin/sh\necho \"\$0 \$*\" >>/tmp/systemd.calls\n" >/usr/local/bin/$c
    chmod 755 /usr/local/bin/$c; done'
}

teardown_file() {
  xc_cleanup "$IMAGE"
}

teardown() {
  # A test that failed with the JVM frozen leaves it running for the next ones.
  docker kill -s CONT "$XC_XWIKI" >/dev/null 2>&1 || true
  in_xwiki xinit maint off >/dev/null 2>&1 || true
}

health() { run --separate-stderr in_xwiki xinit check --health --format json; }

# every_docker_check_passed: none of the health checks that Docker ran said unhealthy.
every_docker_check_passed() {
  local codes
  codes="$(docker inspect -f '{{range .State.Health.Log}}{{.ExitCode}} {{end}}' "$XC_XWIKI")"
  [ -z "${codes//[0 ]/}" ] || { echo "exit codes of the health checks: $codes"; return 1; }
}

# dumps_in_output: print how many thread dumps the JVM wrote to the output of its container.
dumps_in_output() { docker logs "$XC_XWIKI" 2>&1 | grep -c '^Full thread dump ' || true; }
# dumps_in_output_are <number>
dumps_in_output_are() { [ "$(dumps_in_output)" -eq "$1" ]; }

# The first test: it follows XWiki from its start.
@test "S-CONT-05 a starting XWiki is never unhealthy" {
  local seen="" reason end=$(($(date +%s) + 300))
  while :; do
    health
    [ "$status" -eq 0 ] || { echo "exit $status after '$seen': $output"; return 1; }
    [ "$(json "d['health']['healthy']")" = True ]
    reason="$(json "' '.join(r['reason'] for r in d['results'] if r['check'] in ('http', 'layout'))")"
    [[ " $seen " == *" $reason "* ]] || seen+="${seen:+ }$reason"
    [ "$reason" = wizard ] && break
    [ "$(date +%s)" -lt "$end" ] || { echo "no answer of XWiki after 300 s: $seen"; return 1; }
    sleep 2
  done
  echo "what the checks said in turn: $seen" >&2
  # It was watched before it answered: while its JVM was not there, did not answer, or
  # initialized.
  [ "$seen" != wizard ]
  # Docker heard the same, and says healthy.
  wait_for 30 docker_health_is "$XC_XWIKI" healthy
  every_docker_check_passed
  [ "$(docker inspect -f '{{.State.Health.FailingStreak}}' "$XC_XWIKI")" -eq 0 ]
}

@test "S-CONT-01 xinit finds XWiki in its container with no configuration, and every check runs" {
  run --separate-stderr in_xwiki xinit layout --format json
  [ "$status" -eq 0 ]
  [ "$(json "d['layout']['PROFILE']['value']")" = container ]
  [ "$(json "d['layout']['BASE_URL']['value']")" = http://localhost:8080 ]
  [ "$(json "d['layout']['JVM_PID']['value']")" = 1 ]
  [ "$(json "d['layout']['DB_HOST']['value']")" = db ]
  [ "$(json "d['layout']['LOG_SOURCE']['value']")" = file:/usr/local/xwiki/data/logs/xwiki.log ]

  run --separate-stderr in_xwiki xinit check --format json
  # The wizard is pending: a warn, and nothing worse.
  [ "$status" -eq 1 ]
  [ "$(of process)" = "ok running" ]
  [ "$(of http)" = "warn wizard" ]
  [ "$(of rest)" = "ok ok" ]
  [ "$(of oom)" = "ok ok" ]
  [ "$(of db)" = "ok port-only" ]
  [ "$(of disk)" = "ok ok" ]
}

@test "S-CONT-01 the health check says healthy, and writes nothing" {
  in_xwiki sh -c 'rm -rf /var/lib/xinit /run/xinit; touch /tmp/before'
  health
  [ "$status" -eq 0 ]
  [ "$(json "d['health']['healthy']") $(json "d['health']['reason']")" = "True healthy" ]
  [ "$(json "' '.join(r['check'] for r in d['results'])")" = "process http oom" ]
  docker_health_is "$XC_XWIKI" healthy
  run in_xwiki sh -c 'ls -d /var/lib/xinit /run/xinit 2>/dev/null; find /tmp /usr/local/xwiki/data -newer /tmp/before -name "*xinit*"'
  [ -z "$output" ]
}

@test "S-CONT-01 a report made in the container holds the log, and says where the thread dumps are" {
  local before
  before="$(dumps_in_output)"
  run --separate-stderr in_xwiki xinit report --output /tmp/report.tar.gz --format json
  [ "$status" -eq 0 ]
  [ "$(json "d['sections']['log']")" = ok ]
  # The image has no tool to ask the JVM: it got a signal, and answered in the output of the
  # container, where xinit cannot read.
  [ "$(json "d['thread_dumps']")" = 0 ]
  [[ "$(json "d['sections']['threads']")" == "skipped: the JVM was asked 3 times with a signal"* ]]
  wait_for 20 dumps_in_output_are "$((before + 3))"
  unpack_report "$XC_XWIKI" /tmp/report.tar.gz
  grep -q "^20[0-9][0-9]-[0-9][0-9]-[0-9][0-9] " "$R/log.txt"
  [ -s "$R/jvm.txt" ]
  [ ! -e "$R/threads" ]
  in_xwiki rm -f /tmp/report.tar.gz
}

@test "S-CONT-02 a frozen JVM is unhealthy within the timeout, and Docker restarts nothing" {
  local started
  # Before the end of the grace period it would be a JVM that starts.
  wait_for $((GRACE + 30)) eval '[ "$(jvm_age)" -gt "$GRACE" ]'
  docker kill -s STOP "$XC_XWIKI"
  started="$(date +%s)"
  health
  [ "$status" -eq 1 ]
  [ "$(json "d['health']['healthy']") $(json "' '.join(d['health']['failed'])")" = "False http" ]
  [ "$(of http)" = "crit timeout" ]
  [ "$(of process)" = "ok running" ]
  # The image gives a page 10 seconds, and Docker gives the check 30.
  [ "$(($(date +%s) - started))" -lt 25 ]
  # Three checks in a row, for Docker.
  wait_for 120 docker_health_is "$XC_XWIKI" unhealthy
  [ "$(docker inspect -f '{{.State.Status}} {{.RestartCount}}' "$XC_XWIKI")" = "running 0" ]

  docker kill -s CONT "$XC_XWIKI"
  wait_for 60 docker_health_is "$XC_XWIKI" healthy
}

@test "S-CONT-02 during a maintenance a frozen JVM is not unhealthy" {
  in_xwiki xinit maint on --for 10m
  docker kill -s STOP "$XC_XWIKI"
  health
  [ "$status" -eq 0 ]
  [ "$(json "d['health']['healthy']") $(json "d['health']['reason']")" = "True maintenance" ]
  [ "$(json "' '.join(d['health']['failed'])")" = http ]
  in_xwiki xinit maint off
  health
  [ "$status" -eq 1 ]
  docker kill -s CONT "$XC_XWIKI"
  wait_for 60 docker_health_is "$XC_XWIKI" healthy
}

# The last test: it looks at what all the others left.
@test "S-CONT-01 xinit never called systemd in the container" {
  # The container is there, with no trace of a call.
  run in_xwiki sh -c 'test -x /usr/local/bin/systemctl && test ! -e /tmp/systemd.calls'
  [ "$status" -eq 0 ]
  # And a call would have left one.
  run in_xwiki sh -c 'systemctl is-active x && cat /tmp/systemd.calls'
  [ "$status" -eq 0 ]
  [[ "$output" == *"systemctl is-active x"* ]]
}
