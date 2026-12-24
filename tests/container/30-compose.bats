#!/usr/bin/env bats
# The compose example, container/examples/compose.yaml, as it is: XWiki, its database, xinit
# beside XWiki, and the container that holds the PID namespace they share. `xinit run` watches,
# tells when XWiki fails, and restarts it when asked to.
#
# A JVM is frozen from inside the namespace: `docker kill`, with any signal, marks a container
# as stopped by hand, and Docker then no longer applies its restart policy.

load helpers

IMAGE="xinit-test/xinit:$XC_PREFIX"
PROJECT="$XC_PREFIX-compose"
XINIT="$PROJECT-xinit-1"
XWIKI="$PROJECT-xwiki-1"

compose() {
  XINIT_IMAGE="$IMAGE" DB_PASSWORD="$XC_DB_PASSWORD" docker compose -p "$PROJECT" \
    -f "$XC_REPO/container/examples/compose.yaml" -f "$BATS_FILE_TMPDIR/test.yaml" "$@"
}

setup_file() {
  xc_build_sidecar "$IMAGE"
  # What the tests change: no port on the host, the images under test, and a loop that goes
  # faster than the one of a real installation.
  cat >"$BATS_FILE_TMPDIR/test.yaml" <<YAML
services:
  xwiki:
    image: $XC_XWIKI_IMAGE
    ports: !reset []
  db:
    image: $XC_DB_IMAGE
  xinit:
    environment:
      XINIT_RUN_INTERVAL: 10s
      XINIT_RESTART_AFTER: "2"
      XINIT_STARTUP_GRACE: "60"
      XINIT_HTTP_TIMEOUT: "5"
YAML
  compose up -d --no-build
}

teardown_file() {
  local name
  for name in $(compose ps -a --format '{{.Name}}'); do
    docker logs "$name" >"$XC_OUT/container-$name.log" 2>&1 || true
  done
  compose down -v >/dev/null 2>&1 || true
  xc_cleanup "$IMAGE" "xinit-test/alpine-ca:$XC_PREFIX"
}

in_xinit() { docker exec -i "$XINIT" "$@"; }
# xwiki_answers: XWiki has started: the one of the official image shows its wizard.
xwiki_answers() {
  run --separate-stderr in_xinit xinit check --format json http
  [ "$(of http)" = "warn wizard" ]
}
# jvm: print the PID of the JVM of XWiki, as xinit sees it.
jvm() { in_xinit pgrep -o -x java; }
# jvm_older_than <seconds>: the grace period of the start is over.
jvm_older_than() { [ "$(in_xinit ps -o etimes= -p "$(jvm)" | tr -d ' ')" -gt "$1" ]; }
# said <text>: how many lines of the output of xinit hold this text.
said() { docker logs "$XINIT" 2>&1 | grep -c -F -- "$1" || true; }
said_once() { [ "$(said "$1")" = 1 ]; }
# stored <KEY>: a value of the state of xinit watch.
stored() { in_xinit sed -n "s/^$1=//p" /var/lib/xinit/default/state; }
state_is() { [ "$(stored "$1")" = "$2" ]; }
restarts_of_xwiki() { docker inspect -f '{{.RestartCount}}' "$XWIKI"; }
xwiki_restarted() { [ "$(restarts_of_xwiki)" = "$1" ]; }
reports() { in_xinit sh -c 'ls /var/lib/xinit/default/reports 2>/dev/null | wc -l'; }

@test "S-CONT-07 the compose example starts XWiki, and xinit beside it watches" {
  wait_for 300 xwiki_answers
  run --separate-stderr in_xinit xinit layout --format json
  [ "$status" -eq 0 ]
  [ "$(json "d['layout']['PROFILE']['value']")" = container ]
  [ "$(json "d['layout']['JVM_PID']['value']")" = "$(jvm)" ]
  # The loop has run, and found XWiki healthy: its wizard is a warning.
  wait_for 60 state_is FAILURES 0
  said_once "watching XWiki every 10s"
  [ "$(said "notification (")" = 0 ]
  [ "$(reports)" = 0 ]
  # The example gives xinit no capability and no privilege.
  [ "$(docker inspect -f '{{.HostConfig.CapAdd}} {{.HostConfig.Privileged}}' "$XINIT")" = "[] false" ]
}

@test "S-CONT-06 by default xinit restarts nothing: a frozen JVM is told once, with a report" {
  local pid
  wait_for 120 jvm_older_than 70
  pid="$(jvm)"
  in_xinit kill -STOP "$pid"
  wait_for 180 said_once "notification (failing)"
  [ "$(reports)" = 1 ]
  # A few runs later: nothing more was told, and nothing was done to XWiki.
  sleep 30
  said_once "notification (failing)"
  [ "$(reports)" = 1 ]
  [ "$(restarts_of_xwiki)" = 0 ]
  [ "$(jvm)" = "$pid" ]
  [ "$(in_xinit ps -o stat= -p "$pid" | cut -c1)" = T ]

  in_xinit kill -CONT "$pid"
  wait_for 60 state_is FAILURES 0
}

@test "S-CONT-06 on request xinit stops a frozen JVM, and Docker starts XWiki again" {
  local pid
  pid="$(jvm)"
  # The configuration is read at each run.
  in_xinit sh -c 'mkdir -p /etc/xinit && echo CONTAINER_RESTART=signal >/etc/xinit/xinit.conf'
  in_xinit kill -STOP "$pid"
  wait_for 240 xwiki_restarted 1
  said_once "notification (restart)"
  [ "$(reports)" = 2 ]
  [ "$(stored LAST_RESTART)" -gt 0 ]
  # XWiki is back, with another JVM, and xinit never stopped.
  wait_for 300 xwiki_answers
  [ "$(jvm)" != "$pid" ]
  wait_for 60 state_is FAILURES 0
  [ "$(restarts_of_xwiki)" = 1 ]
  [ "$(docker inspect -f '{{.RestartCount}} {{.State.Status}}' "$XINIT")" = "0 running" ]
  # Nothing is left of the reports but their archives.
  [ -z "$(in_xinit ls /tmp)" ]
}

@test "S-CONT-07 xinit stops in time, and stops and starts without XWiki" {
  local pid before after
  pid="$(jvm)"
  before="$(date +%s)"
  compose stop xinit
  after="$(date +%s)"
  [ "$((after - before))" -lt 60 ]
  [ "$(docker inspect -f '{{.State.ExitCode}}' "$XINIT")" = 0 ]
  [ "$(docker inspect -f '{{.State.Status}}' "$XWIKI")" = running ]

  compose start xinit
  wait_for 60 xwiki_answers
  [ "$(jvm)" = "$pid" ]
  [ "$(restarts_of_xwiki)" = 1 ]
  [ "$(said "watching XWiki every 10s")" = 2 ]
}
