#!/usr/bin/env bats
# `xinit watch` and `xinit run` beside XWiki in a container: what is done when XWiki fails
# there, and the loop that stands for the timer. Scenarios S-CONT-06 and S-CONT-07 of
# docs/TESTING.md, on fakes.

load helpers

setup() {
  use_fixture docker-postgres-tomcat
  use_state
  export FAKE_REST_BODY='{"links":[],"version":"17.10.16","syntaxes":[]}'
  STATE_DIR="$XINIT_STATE_DIR/default"
  # xinit is in a container of its own, which sees the processes of XWiki: its JVM is the
  # process 115, and its files are behind /proc/115/root.
  PROC="$XINIT_ROOT/proc"
  mkdir -p "$PROC/115/root"
  mv "$XINIT_ROOT/usr" "$PROC/115/root/usr"
  echo java >"$PROC/115/comm"
  echo docker-init >"$PROC/1/comm"
  mkdir -p "$PROC/115/root/usr/local/xwiki/data/logs"
  : >"$PROC/115/root/usr/local/xwiki/data/logs/xwiki.log"
  printf 'BASE_URL=http://xwiki:8080\n' >"$XINIT_CONF_DIR/xinit.conf"
}

# set_conf <KEY=value>...: add settings to the configuration.
set_conf() { printf '%s\n' "$@" >>"$XINIT_CONF_DIR/xinit.conf"; }

# watch_at <seconds after $NOW> [xinit watch arguments...]: one run at that time, in JSON.
watch_at() {
  local offset="$1"
  shift
  XINIT_TEST_NOW=$((NOW + offset)) run --separate-stderr "$XINIT" watch --format json "$@"
}
w() { json "d['watch']['$1']"; }
notified() { json "d['watch']['notification'] and d['watch']['notification']['event']"; }
stored() { sed -n "s/^$1=//p" "$STATE_DIR/state"; }
failing() { export FAKE_CURL_EXIT=28 FAKE_CURL_ERROR="Operation timed out"; }
healed() { unset FAKE_CURL_EXIT FAKE_CURL_ERROR; }
# signals: the signals the JVM got, but the questions (0) and the thread dumps (QUIT).
signals() { calls kill | grep -v -e '^-s 0 ' -e '^-s QUIT ' | tr '\n' ' '; }

# jvm_stops_on <signal>: the JVM is there until it gets this signal. "never": it stays.
jvm_stops_on() {
  fake kill "
    case \"\$2\" in
      0) [ ! -e '$FAKEBIN/jvm-gone' ] ;;
      $1) touch '$FAKEBIN/jvm-gone' ;;
    esac"
}

@test "S-CONT-06 watch: in a container nothing is restarted unless asked: the failure is told once" {
  failing
  watch_at 0
  [ "$(w reason)" = counting ]
  watch_at 60
  [ "$(w reason)" = counting ]
  [ -z "$(notified)" ]
  watch_at 120
  [ "$status" -eq 0 ]
  [ "$(w action)" = none ]
  [ "$(w reason)" = no-restart ]
  [ "$(notified)" = failing ]
  [ "$(w restart_ok)" = "" ]
  [ -f "$(w report)" ]
  [ -z "$(signals)" ]
  [ -z "$(calls systemctl)" ]

  # Once: not at each run.
  watch_at 180
  [ "$(w reason)" = no-restart ]
  [ -z "$(notified)" ]
  [ "$(w failures)" = 4 ]

  # Again after XWiki was healthy.
  healed
  watch_at 240
  [ "$(w reason)" = healthy ]
  failing
  watch_at 300
  watch_at 360
  watch_at 420
  [ "$(w reason)" = no-restart ]
  [ "$(notified)" = failing ]
  [ -z "$(signals)" ]
}

@test "S-CONT-06 watch: once restarts are asked for, an XWiki that was told to fail is restarted" {
  failing
  watch_at 0
  watch_at 60
  watch_at 120
  [ "$(w reason)" = no-restart ]
  [ "$(notified)" = failing ]
  # The administrator answers the notification: the failure that was told is no restart that
  # did not help.
  set_conf CONTAINER_RESTART=signal
  jvm_stops_on TERM
  watch_at 180
  [ "$status" -eq 0 ]
  [ "$(w action)" = restart ]
  [ "$(w reason)" = threshold ]
  [ "$(w restart_ok)" = True ]
  [[ "$(signals)" == *"-s TERM 115"* ]]
}

@test "S-CONT-06 watch: a JVM that ended during the report gets no signal" {
  set_conf CONTAINER_RESTART=signal
  failing
  watch_at 0
  watch_at 60
  # The thread dumps are asked with a signal: the JVM is gone by then, and what runs the
  # container starts XWiki again.
  fake kill "rm -f '$PROC/115/comm'"
  watch_at 120
  [ "$(w action)" = restart ]
  # xinit did not restart it, and says so.
  [ "$(w restart_ok)" = False ]
  [[ "$(signals)" != *TERM* ]]
  [[ "$(signals)" != *KILL* ]]
}

@test "S-CONT-06 watch: a JVM that nothing tells to be the one of this container gets no signal" {
  # xinit is in the container of XWiki, and cannot see the root of the JVM in sight: in a pod
  # it may be the JVM of another container.
  mv "$PROC/115/root/usr" "$XINIT_ROOT/usr"
  rmdir "$PROC/115/root"
  printf 'BASE_URL=http://localhost:8080\nCONTAINER_RESTART=signal\n' >"$XINIT_CONF_DIR/xinit.conf"
  failing
  watch_at 0
  watch_at 60
  watch_at 120
  [ "$(w action)" = restart ]
  [ "$(w restart_ok)" = False ]
  [[ "$(signals)" != *TERM* ]]
  # Unless the administrator names it.
  mkdir -p "$XINIT_ROOT/run"
  echo 115 >"$XINIT_ROOT/run/xwiki.pid"
  set_conf PID_FILE=/run/xwiki.pid
  jvm_stops_on TERM
  watch_at 1200
  [ "$(w restart_ok)" = True ]
  [[ "$(signals)" == *"-s TERM 115"* ]]
  rm -f "$FAKEBIN"/jvm-gone "$FAKEBIN"/kill.calls "$XINIT_ROOT/run/xwiki.pid"
  # Its own JVM, whose root is the one of xinit, is stopped.
  ln -s "$XINIT_ROOT" "$PROC/115/root"
  jvm_stops_on TERM
  watch_at 2400
  [ "$(w action)" = restart ]
  [ "$(w restart_ok)" = True ]
  [[ "$(signals)" == *"-s TERM 115"* ]]
}

@test "S-CONT-06 watch: a dry run says that nothing would be restarted" {
  failing
  watch_at 0
  watch_at 60
  watch_at 120 --dry-run
  [ "$(w action)" = none ]
  [ "$(w reason)" = no-restart ]
  [ -z "$(notified)" ]
}

@test "S-CONT-06 watch: on request the JVM gets SIGTERM and SIGCONT, and the restart is done once it is gone" {
  set_conf CONTAINER_RESTART=signal
  jvm_stops_on TERM
  failing
  watch_at 0
  watch_at 60
  [ -z "$(signals)" ]
  watch_at 120
  [ "$status" -eq 0 ]
  [ "$(w action)" = restart ]
  [ "$(w reason)" = threshold ]
  [ "$(w restart_ok)" = True ]
  [ "$(notified)" = restart ]
  [ "$(signals)" = "-s TERM 115 -s CONT 115 " ]
  [ "$(stored LAST_RESTART)" = $((NOW + 120)) ]
  [ -z "$(calls systemctl)" ]

  # The cooldown holds, as on a host.
  watch_at 180
  [ "$(w reason)" = cooldown ]
  [ "$(signals)" = "-s TERM 115 -s CONT 115 " ]
}

@test "S-CONT-06 watch: a JVM that does not stop after SIGTERM gets SIGKILL" {
  set_conf CONTAINER_RESTART=signal RESTART_AFTER=1
  jvm_stops_on KILL
  failing
  watch_at 0
  [ "$(w action)" = restart ]
  [ "$(w restart_ok)" = True ]
  [ "$(signals)" = "-s TERM 115 -s CONT 115 -s KILL 115 " ]
  # It was given a minute, one second at a time.
  [ "$(calls sleep | grep -c '^1$')" = 60 ]
}

@test "S-CONT-06 watch: a JVM that SIGKILL does not end is a failed restart" {
  set_conf CONTAINER_RESTART=signal RESTART_AFTER=1
  jvm_stops_on never
  failing
  watch_at 0
  [ "$status" -eq 3 ]
  [ "$(w action)" = restart ]
  [ "$(w restart_ok)" = False ]
  [ "$(notified)" = restart ]
  [ "$(signals)" = "-s TERM 115 -s CONT 115 -s KILL 115 " ]
}

@test "S-CONT-06 watch: a JVM that takes no signal from xinit is a failed restart" {
  set_conf CONTAINER_RESTART=signal RESTART_AFTER=1
  fake kill 'exit 1'
  failing
  watch_at 0
  [ "$status" -eq 3 ]
  [ "$(w restart_ok)" = False ]
  [ "$(signals)" = "-s TERM 115 " ]
}

@test "S-CONT-06 watch: with no JVM in sight there is nothing to stop, and the restart fails" {
  set_conf CONTAINER_RESTART=signal RESTART_AFTER=1 PROFILE=container
  rm -rf "$PROC/115"
  failing
  watch_at 0
  [ "$status" -eq 3 ]
  [ "$(w action)" = restart ]
  [ "$(w restart_ok)" = False ]
  [ -z "$(signals)" ]
}

@test "S-CONT-06 watch: a user who is not root stops the JVM itself: no unit acts for it" {
  set_conf CONTAINER_RESTART=signal RESTART_AFTER=1
  export FAKE_UID=1000 FAKE_USER=xwiki FAKE_STATE_OWNER=1000:1000
  jvm_stops_on TERM
  failing
  watch_at 0
  [ "$(w restart_ok)" = True ]
  [ "$(signals)" = "-s TERM 115 -s CONT 115 " ]
  [ ! -e "$FAKEBIN/requests.log" ]
}

@test "S-CONT-06 watch: RESTART_CMD is what restarts XWiki in a container too" {
  set_conf "RESTART_CMD=myrestart xwiki" RESTART_AFTER=1
  fake myrestart ''
  failing
  watch_at 0
  [ "$(w action)" = restart ]
  [ "$(w restart_ok)" = True ]
  [ "$(calls myrestart)" = xwiki ]
  [ -z "$(signals)" ]
}

@test "watch: CONTAINER_RESTART is no or signal" {
  set_conf CONTAINER_RESTART=yes
  watch_at 0
  [ "$status" -eq 3 ]
  [ -z "$output" ]
}

# ---- xinit run ----------------------------------------------------------------------------------

# pauses: how many times the loop waited for its interval, in seconds.
pauses() { calls sleep | grep -c "^$1\$" || true; }
# logged <text>: how many lines of what xinit run wrote start with this, after the instance.
logged() {
  # shellcheck disable=SC2154  # $stderr is set by bats' run
  printf '%s\n' "$stderr" | grep -c -F -- "xinit: instance default: $1" || true
}

@test "S-CONT-07 run: watch runs again and again, and what it records goes to the output" {
  failing
  run --separate-stderr "$XINIT" run --count 4
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  # Four runs, with a pause of a minute between two.
  [ "$(stored FAILURES)" = 4 ]
  [ "$(pauses 60)" = 3 ]
  # The third told that XWiki fails: once, and in the output, since there is no system log.
  [ "$(logged "notification (failing): ")" = 1 ]
  [ "$(logged "report stored in ")" = 1 ]
  [ -z "$(calls logger)" ]
}

@test "S-CONT-07 run: a run of watch has a time limit, and one that was stopped is told" {
  run --separate-stderr "$XINIT" run --count 1
  [ "$status" -eq 0 ]
  [[ "$(calls timeout)" == "-k 30 900 $XINIT -i default watch"* ]]
  FAKE_RUN_TIMEOUT=124 run --separate-stderr "$XINIT" run --count 2
  [ "$status" -eq 124 ]
  [ "$(logged "a run of xinit watch did not end in 15m and was stopped")" = 2 ]
  [ "$(pauses 60)" = 1 ]
  # A run that had to be killed: the status is the one of a signal, and the run is gone.
  fake kill 'case "$2" in 0) exit 1 ;; esac'
  FAKE_RUN_TIMEOUT=137 run --separate-stderr "$XINIT" run --count 1
  [ "$status" -eq 137 ]
  [ "$(logged "a run of xinit watch did not end in 15m and was stopped")" = 1 ]
}

@test "S-CONT-07 run: a healthy XWiki leaves nothing in the output but the start" {
  run --separate-stderr "$XINIT" run --count 3
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ "$(stored FAILURES)" = 0 ]
  [ "$(logged "")" = 1 ]
  [ "$(logged "watching XWiki every ")" = 1 ]
}

@test "S-CONT-07 run: a run that fails does not end the loop, and --count gives its status" {
  set_conf RESTART_AFTER=never
  run --separate-stderr "$XINIT" run --count 3
  [ "$status" -eq 3 ]
  [ "$(pauses 60)" = 2 ]
  [ "$(logged "a run of xinit watch ended with status 3")" = 3 ]
}

@test "S-CONT-07 run: the instance and what -o sets reach each run, and RUN_INTERVAL is the pause" {
  jvm_stops_on TERM
  failing
  run --separate-stderr "$XINIT" -o RESTART_AFTER=2 -o CONTAINER_RESTART=signal -o RUN_INTERVAL=5min run --count 2
  [ "$status" -eq 0 ]
  [ "$(pauses 300)" = 1 ]
  [ "$(pauses 60)" = 0 ]
  [ "$(signals)" = "-s TERM 115 -s CONT 115 " ]
  [ "$(logged "notification (restart): ")" = 1 ]
}

@test "run: a wrong argument, count or interval is refused" {
  run --separate-stderr "$XINIT" run --count many
  [ "$status" -eq 64 ]
  run --separate-stderr "$XINIT" run --forever
  [ "$status" -eq 64 ]
  run --separate-stderr "$XINIT" -o RUN_INTERVAL=0 run --count 1
  [ "$status" -eq 3 ]
  run --separate-stderr "$XINIT" -o RUN_INTERVAL=often run --count 1
  [ "$status" -eq 3 ]
  [ -z "$(calls sleep)" ]
}
