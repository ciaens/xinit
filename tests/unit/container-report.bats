#!/usr/bin/env bats
# `xinit report` where the output of the JVM is not in the journal: in a container, and on a
# host whose XWiki logs to a file. The thread dumps come from jattach or jcmd when one can ask
# the JVM, and the log from the file.

load helpers

# What `jattach <pid> threaddump` printed for the JVM of the official image.
JATTACH="$FIXTURES/jattach/threaddump.txt"

setup() {
  use_fixture docker-postgres-tomcat
  use_state
  # A few minutes after the out-of-memory error of the log fixture: 2026-12-23 15:20:00 UTC.
  NOW=1798039200
  TMPDIR="$BATS_TEST_TMPDIR/tmp"
  mkdir -p "$TMPDIR"
  export TZ=UTC XINIT_TEST_NOW="$NOW" TMPDIR
  export FAKE_REST_BODY='{"links":[],"version":"17.10.16","syntaxes":[]}'
  DATA="$XINIT_ROOT/usr/local/xwiki/data"
  mkdir -p "$DATA/logs"
  for n in {1..40}; do
    printf '2026-12-23 15:19:%02d,000 [main] INFO  o.x.Example - line %d \n' "$n" "$n"
  done >"$DATA/logs/xwiki.log"
  PROC="$XINIT_ROOT/proc"
  printf '0.50 0.40 0.30 2/345 6789\n' >"$PROC/loadavg"
  printf 'MemTotal:        8388608 kB\nMemAvailable:    4194304 kB\n' >"$PROC/meminfo"
}

# sidecar: xinit runs in another container, which sees the processes of XWiki: its JVM is the
# process 115, and its files are behind /proc/115/root.
sidecar() {
  mkdir -p "$PROC/115/root" "$PROC/115/ns" "$PROC/self/ns"
  mv "$XINIT_ROOT/usr" "$PROC/115/root/usr"
  echo java >"$PROC/115/comm"
  echo docker-init >"$PROC/1/comm"
  DATA="$PROC/115/root/usr/local/xwiki/data"
  # Each container has its network.
  ln -s 'net:[4026532413]' "$PROC/115/ns/net"
  ln -s 'net:[4026532360]' "$PROC/self/ns/net"
  printf 'BASE_URL=http://xwiki:8080\n' >"$XINIT_CONF_DIR/xinit.conf"
}

report() { run --separate-stderr "$XINIT" report --format json "$@"; }
section() { json "d['sections'].get('$1')"; }
unpack() {
  rm -rf "$BATS_TEST_TMPDIR/unpacked"
  mkdir "$BATS_TEST_TMPDIR/unpacked"
  tar -xzf "$(json 'd["report"]')" -C "$BATS_TEST_TMPDIR/unpacked"
  local found=("$BATS_TEST_TMPDIR"/unpacked/*)
  [ "${#found[@]}" -eq 1 ]
  R="${found[0]}"
}
# as_other_user: commands that a test runs "as another user" run as the user of the tests, and
# leave a trace.
as_other_user() {
  fake setsid 'while [[ "$1" == -* ]]; do shift; done; exec "$@"'
  fake setpriv 'while [ "$1" != -- ]; do shift; done; shift; exec "$@"'
}

# ---- thread dumps

@test "S-CONT-03 report: a sidecar gets the thread dumps with jattach" {
  sidecar
  fake jattach "cat '$JATTACH'"
  report
  [ "$status" -eq 0 ]
  [ "$(json 'd["thread_dumps"]')" = 3 ]
  [ "$(section threads)" = ok ]
  [ "$(calls jattach)" = "115 threaddump
115 threaddump
115 threaddump" ]
  # The JVM gets no signal from xinit, and nothing is asked in a journal.
  [ -z "$(calls kill)" ]
  [ -z "$(calls journalctl)" ]
  [ "$(calls sleep | grep -cx 5)" = 2 ]
  unpack
  for n in 1 2 3; do
    [ "$(head -n 1 "$R/threads/dump-$n.txt")" = "2026-12-23 15:57:12" ]
    [ "$(grep -c '^Full thread dump' "$R/threads/dump-$n.txt")" = 1 ]
    [ "$(grep -c '^"' "$R/threads/dump-$n.txt")" = 12 ]
    # What jattach says of itself is not a part of a dump.
    [ "$(grep -c "Connected to remote JVM\|JVM response code" "$R/threads/dump-$n.txt")" = 0 ]
  done
  [ ! -e "$R/threads/dump-4.txt" ]
  grep -q "^Thread dumps: 3 (threads in each: 12, 12, 12)$" "$R/summary.txt"
}

@test "report: jcmd is asked when there is no jattach, as the user of the JVM" {
  fake jcmd "echo '1:'; tail -n +3 '$JATTACH'"
  report
  [ "$status" -eq 0 ]
  [ "$(json 'd["thread_dumps"]')" = 3 ]
  [ "$(calls jcmd)" = "1 Thread.print
1 Thread.print
1 Thread.print" ]
  [ -z "$(calls kill)" ]
  unpack
  [ "$(head -n 1 "$R/threads/dump-1.txt")" = "2026-12-23 15:57:12" ]
  [ "$(cat "$R/threads/dump-1.txt" "$R/threads/dump-2.txt" | grep -cx "1:")" = 0 ]
}

@test "report: jattach and jcmd are left alone by a user who is not the one of the JVM" {
  fake jattach "cat '$JATTACH'"
  fake jcmd "echo '1:'; tail -n +3 '$JATTACH'"
  FAKE_UID=1000 FAKE_USER=xinit report
  [ "$status" -eq 0 ]
  [ -z "$(calls jattach)" ]
  [ -z "$(calls jcmd)" ]
  [ "$(json 'd["thread_dumps"]')" = 0 ]
}

@test "S-CONT-01 report: without a tool the JVM is asked with a signal, and the report says where its dumps are" {
  report
  [ "$status" -eq 0 ]
  [ "$(json 'd["thread_dumps"]')" = 0 ]
  [[ "$(section threads)" == "skipped: the JVM was asked 3 times with a signal"* ]]
  [[ "$(section threads)" == *"output of its container"* ]]
  [ "$(calls kill)" = "-s QUIT 1
-s QUIT 1
-s QUIT 1" ]
  [ "$(calls sleep | grep -cx 5)" = 2 ]
  [ -z "$(calls journalctl)" ]
  [ -z "$(calls systemctl)" ]
}

@test "report: a JVM that does not answer jattach is asked with a signal" {
  # A frozen JVM: jattach waits until it is stopped.
  fake jattach 'exit 124'
  report
  [ "$status" -eq 0 ]
  [ "$(calls jattach)" = "1 threaddump" ]
  [ "$(calls kill | grep -c QUIT)" = 3 ]
  [ "$(json 'd["thread_dumps"]')" = 0 ]
}

@test "report: on a host whose JVM writes to a file, the thread dumps are read from it" {
  local log
  use_other_fixture war-tomcat10-pgsql
  printf '%s\n' UNIT=tomcat10 WEBAPP_DIR=/var/lib/tomcat10/webapps/xwiki \
    BASE_URL=http://localhost:8080/xwiki LOG_SOURCE=file:/var/log/tomcat10/catalina.out \
    >"$XINIT_CONF_DIR/xinit.conf"
  log="$XINIT_ROOT/var/log/tomcat10/catalina.out"
  mkdir -p "${log%/*}"
  # An older dump is in the file already: it is not one of this report.
  { echo "23-Dec-2026 15:00:00.000 INFO [main] Server startup"; tail -n +3 "$JATTACH"; } >"$log"
  # The JVM answers a signal in its output.
  fake kill "tail -n +3 '$JATTACH' >>'$log'"
  report
  [ "$status" -eq 0 ]
  [ "$(json 'd["thread_dumps"]')" = 3 ]
  [ "$(section threads)" = ok ]
  [ "$(calls kill | grep -c 'QUIT')" = 3 ]
  # The journal is not asked for the output of the JVM.
  [[ "$(calls journalctl)" != *"--since @"* ]]
  unpack
  [ -s "$R/threads/dump-3.txt" ]
  [ ! -e "$R/threads/dump-4.txt" ]
  [ "$(cat "$R"/threads/dump-*.txt | grep -c "Server startup")" = 0 ]
}

@test "report: a JVM that writes no dump in the file is not asked again" {
  use_other_fixture war-tomcat10-pgsql
  printf '%s\n' UNIT=tomcat10 WEBAPP_DIR=/var/lib/tomcat10/webapps/xwiki \
    BASE_URL=http://localhost:8080/xwiki LOG_SOURCE=file:/var/log/tomcat10/xwiki.log \
    >"$XINIT_CONF_DIR/xinit.conf"
  mkdir -p "$XINIT_ROOT/var/log/tomcat10"
  echo "2026-12-23 15:00:00,000 [main] INFO  a line" >"$XINIT_ROOT/var/log/tomcat10/xwiki.log"
  report
  [ "$status" -eq 0 ]
  [ "$(json 'd["thread_dumps"]')" = 0 ]
  [[ "$(section threads)" == skipped:* ]]
  [ "$(calls kill | grep -c 'QUIT')" = 1 ]
}

# ---- the log

@test "S-CONT-01 report: the end of the log file of XWiki is in the report" {
  report -o REPORT_JOURNAL_LINES=30
  [ "$status" -eq 0 ]
  [ "$(section log)" = ok ]
  [ "$(section journal)" = "" ]
  unpack
  [ "$(wc -l <"$R/log.txt")" = 30 ]
  [ "$(tail -n 1 "$R/log.txt")" = "$(tail -n 1 "$DATA/logs/xwiki.log")" ]
  [ ! -e "$R/journal.txt" ]
}

@test "S-CONT-03 report: a sidecar reads the log in the container of XWiki" {
  sidecar
  report
  [ "$status" -eq 0 ]
  [ "$(section log)" = ok ]
  unpack
  [ "$(wc -l <"$R/log.txt")" = 40 ]
}

@test "report: a log that cannot be read is told, and the report is made" {
  rm "$DATA/logs/xwiki.log"
  report -o LOG_SOURCE=file:/usr/local/xwiki/data/logs/xwiki.log
  [ "$status" -eq 0 ]
  [[ "$(section log)" == skipped:* ]]
}

@test "report: on a host the journal is still what the report holds" {
  use_other_fixture tomcat10-pgsql
  export FAKE_JOURNAL_UNIT="$FIXTURES/journal/thread-dumps-unit.txt"
  report
  [ "$status" -eq 0 ]
  [ "$(section journal)" = ok ]
  [ "$(section log)" = "" ]
  [ "$(json 'd["thread_dumps"]')" = 3 ]
}

# ---- a log in the directory of another user

@test "log file: root reads it as the owner of its directory, when that is another user" {
  as_other_user
  cp "$FIXTURES/logfile/heap-oom-xwiki-log.txt" "$DATA/logs/xwiki.log"
  FAKE_DIR_OWNER=1000 run --separate-stderr "$XINIT" check --format json oom
  [ "$status" -eq 2 ]
  [ "$(json "d['results'][0]['reason']")" = heap ]
  [[ "$(calls setpriv)" == "--reuid=1000 --regid=1000 --clear-groups -- timeout 30 tail "* ]]
  # That user gets no terminal, and nothing of the environment of root.
  [[ "$(calls setsid)" == "--wait setpriv "* ]]
  rm -f "$FAKEBIN"/*.calls
  FAKE_DIR_OWNER=1000 report
  [ "$status" -eq 0 ]
  [ "$(section log)" = ok ]
  [[ "$(calls setpriv)" == *"--reuid=1000 --regid=1000 --clear-groups -- timeout 30 tail -n 2000 -- "* ]]
}

@test "log file: root reads its own directly, and not one in a directory others can write in" {
  as_other_user
  cp "$FIXTURES/logfile/heap-oom-xwiki-log.txt" "$DATA/logs/xwiki.log"
  run --separate-stderr "$XINIT" check --format json oom
  [ "$status" -eq 2 ]
  [ -z "$(calls setpriv)" ]
  chmod 775 "$DATA/logs"
  run --separate-stderr "$XINIT" check --format json oom
  [ "$status" -eq 3 ]
  [ "$(json "d['results'][0]['reason']")" = no-access ]
  [ -z "$(calls setpriv)" ]
  report
  [ "$status" -eq 0 ]
  [[ "$(section log)" == skipped:* ]]
}

@test "log file: in a container only the directory of the log counts, whatever the volume above it" {
  as_other_user
  cp "$FIXTURES/logfile/heap-oom-xwiki-log.txt" "$DATA/logs/xwiki.log"
  # A volume that everyone can write in, as some are mounted, or that belongs to another user.
  chmod 777 "$DATA"
  FAKE_OTHER_DIR="${DATA%/*}" run --separate-stderr "$XINIT" check --format json oom
  [ "$status" -eq 2 ]
  [ -z "$(calls setpriv)" ]
}

# host_log: a host whose XWiki logs to a file, and root looks at it.
host_log() {
  use_other_fixture war-tomcat10-pgsql
  as_other_user
  LOGS="$XINIT_ROOT/opt/tomcat/logs"
  printf '%s\n' UNIT=tomcat10 WEBAPP_DIR=/var/lib/tomcat10/webapps/xwiki \
    BASE_URL=http://localhost:8080/xwiki LOG_SOURCE=file:/opt/tomcat/logs/catalina.out \
    >"$XINIT_CONF_DIR/xinit.conf"
  mkdir -p "$LOGS"
  chmod 755 "$XINIT_ROOT/opt" "$XINIT_ROOT/opt/tomcat" "$LOGS"
  cp "$FIXTURES/logfile/heap-oom-xwiki-log.txt" "$LOGS/catalina.out"
  fake id 'case "$1" in -u) echo 0 ;; -g) echo 998 ;; *) echo root ;; esac'
}
oom() { run --separate-stderr "$XINIT" check --format json oom; }
oom_reason() { json "d['results'][0]['reason']"; }

@test "log file: on a host, who owns a directory above the log decides what is there, and root reads as that user" {
  host_log
  oom
  [ "$(oom_reason)" = heap ]
  [ -z "$(calls setpriv)" ]
  # /opt/tomcat belongs to the user of Tomcat, and its logs directory to root.
  FAKE_OTHER_DIR="$XINIT_ROOT/opt/tomcat" oom
  [ "$(oom_reason)" = heap ]
  [[ "$(calls setpriv)" == "--reuid=998 --regid=998 --clear-groups -- timeout 30 tail "* ]]
}

@test "log file: on a host, root reads nothing under a directory of root that others can write in" {
  host_log
  chmod 777 "$XINIT_ROOT/opt/tomcat"
  oom
  [ "$status" -eq 3 ]
  [ "$(oom_reason)" = no-access ]
  [ -z "$(calls setpriv)" ]
  # A sticky directory is another matter: nobody replaces there what belongs to root.
  chmod 1777 "$XINIT_ROOT/opt/tomcat"
  oom
  [ "$(oom_reason)" = heap ]
}

@test "log file: on a host, a link in the path of the log is followed when root alone can change it" {
  host_log
  mv "$LOGS" "$XINIT_ROOT/opt/tomcat/logs-1"
  ln -s logs-1 "$LOGS"
  oom
  [ "$(oom_reason)" = heap ]
  [ -z "$(calls setpriv)" ]
  # The link is in a directory of another user, who can make it lead elsewhere: nothing is
  # read, as root or as anyone.
  mkdir "$XINIT_ROOT/opt/theirs"
  chmod 755 "$XINIT_ROOT/opt/theirs"
  ln -s ../tomcat/logs-1 "$XINIT_ROOT/opt/theirs/logs"
  printf 'LOG_SOURCE=file:/opt/theirs/logs/catalina.out\n' >>"$XINIT_CONF_DIR/xinit.conf"
  FAKE_OTHER_DIR="$XINIT_ROOT/opt/theirs" oom
  [ "$status" -eq 3 ]
  [ "$(oom_reason)" = no-access ]
  [ -z "$(calls setpriv)" ]
}

@test "log file: on a host, root reads no log named with .. in its path" {
  host_log
  printf 'LOG_SOURCE=file:/opt/tomcat/logs/../logs/catalina.out\n' >>"$XINIT_CONF_DIR/xinit.conf"
  oom
  [ "$status" -eq 3 ]
  [ "$(oom_reason)" = no-access ]
}

@test "log file: what is read has an end, the last bytes of the file" {
  local lib size
  as_other_user
  head -c 17000000 /dev/zero | tr '\0' x >"$DATA/logs/xwiki.log"
  BATS_EXIT_TRAP="$(trap -p EXIT)"
  for lib in core config state; do
    # shellcheck disable=SC1090  # the libraries, as bin/xinit sources them
    source "$XINIT_REPO/lib/xinit/$lib.sh"
  done
  # shellcheck disable=SC2034  # read by xinit_path_keeper
  declare -gA XINIT_LAYOUT=([PROFILE]=container)
  size="$(xinit_logfile_tail "$DATA/logs/xwiki.log" -n 5 | wc -c)"
  eval "$BATS_EXIT_TRAP"
  [ "$size" = 16777216 ]
}

@test "log file: root never reads with its own group, and what it reads has an end" {
  as_other_user
  fake tail 'exec /usr/bin/tail "$@"'
  cp "$FIXTURES/logfile/heap-oom-xwiki-log.txt" "$DATA/logs/xwiki.log"
  # The directory of the log belongs to another user and to the group of root.
  fake id 'case "$1" in -u) echo 0 ;; -g) echo 998 ;; *) echo root ;; esac'
  fake stat "
    case \"\$*\" in
      \"-L -c %u:%g \"*) echo 998:0 ;;
      \"-L -c %u %a \"*) echo \"998 755\" ;;
      *) exec /usr/bin/stat \"\$@\" ;;
    esac"
  run --separate-stderr "$XINIT" check --format json oom
  [ "$status" -eq 2 ]
  [[ "$(calls setpriv)" == "--reuid=998 --regid=998 --clear-groups -- timeout 30 tail "* ]]

  # A user whose group cannot be told: nothing is read.
  rm -f "$FAKEBIN"/*.calls
  fake id 'case "$1" in -u) echo 0 ;; -g) exit 1 ;; *) echo root ;; esac'
  run --separate-stderr "$XINIT" check --format json oom
  [ "$status" -eq 3 ]
  [ -z "$(calls setpriv)" ]
}

@test "log file: a user who is not root reads what that user may read" {
  as_other_user
  cp "$FIXTURES/logfile/heap-oom-xwiki-log.txt" "$DATA/logs/xwiki.log"
  FAKE_UID=1000 FAKE_USER=xinit FAKE_DIR_OWNER=998 run --separate-stderr "$XINIT" check --format json oom
  [ "$status" -eq 2 ]
  [ -z "$(calls setpriv)" ]
}

# ---- what a sidecar sees of another container

@test "S-CONT-03 report: a sidecar does not take its own sockets for those of XWiki" {
  sidecar
  report
  [ "$status" -eq 0 ]
  [[ "$(section sockets)" == skipped:* ]]
  [ -z "$(calls ss)" ]
  # In a pod the containers share their network: the sockets are the ones of XWiki.
  ln -sf 'net:[4026532413]' "$PROC/self/ns/net"
  report
  [ "$(section sockets)" = ok ]
}

@test "S-CONT-03 report: a sidecar reports the disk of XWiki" {
  sidecar
  report
  [ "$status" -eq 0 ]
  [ "$(section disk)" = ok ]
  calls df | grep -qF -- "-- $DATA"
  unpack
  grep -q "permanent directory" "$R/disk.txt"
}
