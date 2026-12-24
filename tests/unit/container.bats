#!/usr/bin/env bats
# The container profile, on the real files of the official image of XWiki
# (tests/fixtures/docker-postgres-tomcat/): xinit in the container of XWiki, in a sidecar that
# shares its PID namespace, and in a sidecar that shares nothing.

load helpers

# The time of the tests: a few minutes after the out-of-memory error of the log fixture.
NOW=1798039200 # 2026-12-23 15:20:00 UTC

setup() {
  use_fixture docker-postgres-tomcat
  export TZ=UTC XINIT_TEST_NOW="$NOW"
  # The version that runs is the one of the fixture.
  export FAKE_REST_BODY='{"links":[],"version":"17.10.16","syntaxes":[]}'
  DATA="$XINIT_ROOT/usr/local/xwiki/data"
  mkdir -p "$DATA/logs"
  : >"$DATA/logs/xwiki.log"
}

# sidecar: xinit runs in another container, which sees the processes of XWiki: its JVM is the
# process 115, and its files are behind /proc/115/root.
sidecar() {
  mkdir -p "$XINIT_ROOT/proc/115/root"
  mv "$XINIT_ROOT/usr" "$XINIT_ROOT/proc/115/root/usr"
  echo java >"$XINIT_ROOT/proc/115/comm"
  echo docker-init >"$XINIT_ROOT/proc/1/comm"
  DATA="$XINIT_ROOT/proc/115/root/usr/local/xwiki/data"
}

# alone: xinit runs in a container that shares nothing with the one of XWiki.
alone() {
  rm -rf "${XINIT_ROOT:?}/usr"
  echo docker-init >"$XINIT_ROOT/proc/1/comm"
}

layout() { run --separate-stderr "$XINIT" layout --format json "$@"; }
value() { json "d['layout']['$1']['value']"; }
source_of() { json "d['layout']['$1']['source']"; }
expect() {
  local got
  got="$(value "$1")"
  [ "$got" = "$2" ] || { echo "$1: expected '$2', got '$got'"; return 1; }
  got="$(source_of "$1")"
  [ "$got" = "${3:-detected}" ] || { echo "$1: expected source '${3:-detected}', got '$got'"; return 1; }
}

check() { run --separate-stderr "$XINIT" check --format json "$@"; }
of() {
  case "$2" in
    metrics.*) json "[r for r in d['results'] if r['check'] == '$1'][0]['metrics'].get('${2#metrics.}')" ;;
    *) json "[r for r in d['results'] if r['check'] == '$1'][0]['$2']" ;;
  esac
}
result() {
  local got
  got="$(of "$1" status) $(of "$1" reason)"
  [ "$got" = "$2 $3" ] || { echo "$1: expected '$2 $3', got '$got': $(of "$1" message)"; return 1; }
}

# ---- layout

@test "S-CONT-01 layout: the official image is found with no configuration" {
  layout
  [ "$status" -eq 0 ]
  [ -z "$stderr" ]
  expect PROFILE container
  [ -z "$(value UNIT)" ]
  expect WEBAPP_DIR /usr/local/tomcat/webapps/ROOT
  expect CONFIG_DIR /usr/local/tomcat/webapps/ROOT/WEB-INF default
  expect PERMDIR /usr/local/xwiki/data
  expect BASE_URL http://localhost:8080
  expect LOG_SOURCE file:/usr/local/xwiki/data/logs/xwiki.log
  expect DB_TYPE postgresql
  expect DB_HOST db
  expect DB_PORT 5432
  expect DB_NAME xwiki
  expect DB_USER xwiki
  expect VERSION 17.10.16
  expect JVM_PID 1
  # There is no systemd in a container: it is not asked anything.
  [ -z "$(calls systemctl)" ]
}

@test "S-CONT-01 layout: XWiki deployed in another context than ROOT" {
  mv "$XINIT_ROOT/usr/local/tomcat/webapps/ROOT" "$XINIT_ROOT/usr/local/tomcat/webapps/wiki"
  layout
  [ "$status" -eq 0 ]
  expect WEBAPP_DIR /usr/local/tomcat/webapps/wiki
  expect BASE_URL http://localhost:8080/wiki
}

@test "S-CONT-01 layout: a JVM that is not the first process of the container is found" {
  echo tini >"$XINIT_ROOT/proc/1/comm"
  mkdir -p "$XINIT_ROOT/proc/7"
  echo java >"$XINIT_ROOT/proc/7/comm"
  layout
  [ "$status" -eq 0 ]
  expect JVM_PID 7
}

@test "S-CONT-01 layout: the JVM of another container that shares its processes is not taken for XWiki's" {
  # A pod: the JVM of another container comes first, and has another root.
  echo pause >"$XINIT_ROOT/proc/1/comm"
  mkdir -p "$XINIT_ROOT/proc/7/root" "$XINIT_ROOT/proc/115"
  echo java >"$XINIT_ROOT/proc/7/comm"
  echo java >"$XINIT_ROOT/proc/115/comm"
  ln -s "$XINIT_ROOT" "$XINIT_ROOT/proc/115/root"
  layout
  [ "$status" -eq 0 ]
  expect JVM_PID 115
  # Nor one whose root cannot be seen, when another is known to be of this container.
  rmdir "$XINIT_ROOT/proc/7/root"
  layout
  expect JVM_PID 115
  # Alone, it is all there is to check.
  rm -r "$XINIT_ROOT/proc/115"
  layout
  expect JVM_PID 7
}

@test "layout: an image that does not keep the log in a file has no log source" {
  rm -f "$DATA/logs/xwiki.log"
  layout
  [ "$status" -eq 0 ]
  [ -z "$(value LOG_SOURCE)" ]
}

@test "layout: the same files on a host that runs systemd are not taken for a container" {
  mkdir -p "$XINIT_ROOT/run/systemd/system"
  layout
  [ "$status" -eq 3 ]
  [ -z "$(value PROFILE)" ]
}

@test "S-CONT-03 layout: a sidecar that shares the PID namespace reads the files of XWiki through its JVM" {
  sidecar
  layout -o BASE_URL=http://xwiki:8080
  [ "$status" -eq 0 ]
  expect PROFILE container
  expect JVM_PID 115
  expect WEBAPP_DIR /usr/local/tomcat/webapps/ROOT
  expect PERMDIR /usr/local/xwiki/data
  expect BASE_URL http://xwiki:8080 config
  expect LOG_SOURCE file:/usr/local/xwiki/data/logs/xwiki.log
  expect DB_HOST db
  expect VERSION 17.10.16
  [ -z "$(calls systemctl)" ]
}

@test "S-CONT-03 layout: a sidecar has to be told the URL of XWiki" {
  sidecar
  layout
  [ "$status" -eq 3 ]
  expect PROFILE container
  [ -z "$(value BASE_URL)" ]
  [[ "$stderr" == *BASE_URL* ]]
}

@test "S-CONT-04 layout: a sidecar that shares nothing knows what it is told" {
  alone
  layout -o PROFILE=container -o BASE_URL=http://xwiki:8080 \
    -o DB_TYPE=postgresql -o DB_HOST=db -o DB_NAME=xwiki -o DB_USER=xwiki
  [ "$status" -eq 0 ]
  expect PROFILE container config
  expect BASE_URL http://xwiki:8080 config
  expect DB_HOST db config
  [ -z "$(value WEBAPP_DIR)" ]
  [ -z "$(value JVM_PID)" ]
  [ -z "$(value LOG_SOURCE)" ]
}

@test "layout: the profile of a container is set in the environment too" {
  alone
  XINIT_PROFILE=container XINIT_BASE_URL=http://xwiki:8080 layout
  [ "$status" -eq 0 ]
  expect PROFILE container config
  expect BASE_URL http://xwiki:8080 config
}

@test "layout: without XWiki in sight and without a profile, nothing is found" {
  alone
  layout
  [ "$status" -eq 3 ]
  [ -z "$(value PROFILE)" ]
}

# ---- checks

@test "S-CONT-01 check: in the container of XWiki every check runs, without systemd" {
  check
  [ "$status" -eq 0 ]
  result process ok running
  [ "$(of process metrics.uptime_seconds)" = 86400 ]
  result http ok ok
  result rest ok ok
  result oom ok ok
  result db ok port-only
  result disk ok ok
  [ -z "$(calls systemctl)" ]
  [ -z "$(calls journalctl)" ]
  [[ "$(calls df)" == *" -- $DATA"* ]]
}

@test "S-CONT-03 check: a sidecar that shares the PID namespace runs every check" {
  sidecar
  check -o BASE_URL=http://xwiki:8080
  [ "$status" -eq 0 ]
  result process ok running
  result oom ok ok
  result disk ok ok
  # The disk and the log are those of the container of XWiki.
  [[ "$(calls df)" == *" -- $XINIT_ROOT/proc/115/root/usr/local/xwiki/data"* ]]
  [ -z "$(calls systemctl)" ]
}

@test "S-CONT-04 check: a sidecar that shares nothing checks what the network shows" {
  alone
  check http rest db -o PROFILE=container -o BASE_URL=http://xwiki:8080 \
    -o DB_TYPE=postgresql -o DB_HOST=db -o DB_PORT=5432 -o DB_NAME=xwiki -o DB_USER=xwiki
  [ "$status" -eq 0 ]
  result http ok ok
  result rest ok ok
  result db ok port-only
  # The other checks cannot tell, and say why.
  check -o PROFILE=container -o BASE_URL=http://xwiki:8080
  [ "$status" -eq 3 ]
  result process unknown no-jvm
  result oom unknown no-journal
  result disk unknown no-permdir
  [ -z "$(calls systemctl)" ]
}

# ---- oom, in a log file

@test "S-OOM-05 oom: java.lang.OutOfMemoryError in the log file of XWiki is crit, heap" {
  cp "$FIXTURES/logfile/heap-oom-xwiki-log.txt" "$DATA/logs/xwiki.log"
  check oom
  [ "$status" -eq 2 ]
  result oom crit heap
  [ "$(of oom metrics.heap_errors)" = 1 ]
  [[ "$(of oom message)" == *"Java heap space"* ]]
  # Nothing tells of a kill by the kernel here: there is no sample for it.
  [ -z "$(of oom metrics.kernel_kills)" ]
  [ -z "$(calls journalctl)" ]
}

@test "S-OOM-05 oom: a sidecar reads the log file in the container of XWiki" {
  sidecar
  cp "$FIXTURES/logfile/heap-oom-xwiki-log.txt" "$DATA/logs/xwiki.log"
  check oom -o BASE_URL=http://xwiki:8080
  result oom crit heap
}

@test "S-OOM-05 oom: an error older than the JVM, or than OOM_WINDOW, does not count" {
  cp "$FIXTURES/logfile/heap-oom-xwiki-log.txt" "$DATA/logs/xwiki.log"
  # The error was logged at 15:11:25. A JVM started at 15:15 is another one.
  FAKE_JVM_AGE=300 check oom
  result oom ok ok
  [ "$(of oom metrics.heap_errors)" = 0 ]
  # A JVM started at 15:10 logged it.
  FAKE_JVM_AGE=600 check oom
  result oom crit heap
  # Unless only the last five minutes are looked at.
  FAKE_JVM_AGE=600 check oom -o OOM_WINDOW=300
  result oom ok ok
}

@test "oom: in a log file, what comes before the first dated line is not counted" {
  { echo 'java.lang.OutOfMemoryError: Java heap space'
    echo '2026-12-23 15:19:00,000 [main] INFO  o.x.Some - fine'
    echo '2026-12-23 15:19:30,000 [http-1] ERROR o.x.Some - a request said java.lang.OutOfMemoryError: no'
  } >"$DATA/logs/xwiki.log"
  check oom
  result oom ok ok
  # The lines the JVM writes itself have no date: they belong with the dated line before them.
  { echo '2026-12-23 15:19:00,000 [main] INFO  o.x.Some - fine'
    echo 'Exception in thread "http-nio-8080-Poller" java.lang.OutOfMemoryError: Java heap space'
    echo 'Exception: java.lang.OutOfMemoryError thrown from the UncaughtExceptionHandler in thread "main"'
  } >"$DATA/logs/xwiki.log"
  check oom
  result oom crit heap
  [ "$(of oom metrics.heap_errors)" = 2 ]
}

@test "oom: a log file that cannot be read is unknown, not ok" {
  check oom -o LOG_SOURCE=file:/usr/local/xwiki/data/logs/none.log
  [ "$status" -eq 3 ]
  result oom unknown no-access
  check oom -o LOG_SOURCE=file:logs/xwiki.log
  result oom unknown bad-config
  # A link is not followed: the log is a file.
  cp "$FIXTURES/logfile/heap-oom-xwiki-log.txt" "$DATA/logs/real.log"
  ln -s real.log "$DATA/logs/link.log"
  check oom -o LOG_SOURCE=file:/usr/local/xwiki/data/logs/link.log
  result oom unknown no-access
  check oom -o LOG_SOURCE=file:/usr/local/xwiki/data/logs/real.log
  result oom crit heap
}

@test "S-OOM-05 oom: on a host whose XWiki logs to a file, the kernel is still asked in the journal" {
  use_other_fixture war-tomcat10-pgsql
  printf '%s\n' UNIT=tomcat10 WEBAPP_DIR=/var/lib/tomcat10/webapps/xwiki \
    BASE_URL=http://localhost:8080/xwiki LOG_SOURCE=file:/var/log/tomcat10/catalina.out \
    >"$XINIT_CONF_DIR/xinit.conf"
  mkdir -p "$XINIT_ROOT/var/log/tomcat10"
  cp "$FIXTURES/logfile/heap-oom-xwiki-log.txt" "$XINIT_ROOT/var/log/tomcat10/catalina.out"
  check oom
  result oom crit heap
  [ "$(of oom metrics.heap_errors)" = 1 ]
  [ "$(of oom metrics.kernel_kills)" = 0 ]
  # Only the kernel's and systemd's messages are read from the journal.
  [[ "$(calls journalctl)" == *"_TRANSPORT=kernel"* ]]
  [[ "$(calls journalctl)" != *" -u "* ]]
  # A journal that cannot be read does not hide the error that the log file tells.
  FAKE_JOURNAL_DENIED=1 check oom
  result oom crit heap
  [ "$(of oom metrics.heap_errors)" = 1 ]
  [ -z "$(of oom metrics.kernel_kills)" ]
  # A kill by the kernel is found there.
  : >"$XINIT_ROOT/var/log/tomcat10/catalina.out"
  echo "tomcat10.service: A process of this unit has been killed by the OOM killer." \
    >"$BATS_TEST_TMPDIR/systemd.txt"
  FAKE_JOURNAL_SYSTEM="$BATS_TEST_TMPDIR/systemd.txt" check oom
  result oom warn kernel
  [ "$(of oom metrics.kernel_kills)" = 1 ]
  # Without an error in the log file, a journal that cannot be read is said.
  FAKE_JOURNAL_DENIED=1 check oom
  result oom unknown no-access
}
