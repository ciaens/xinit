#!/usr/bin/env bats
# The results in the text format of Prometheus: `xinit check --format prom`, and the file that
# `xinit watch` writes with PROM_TEXTFILE_DIR. Scenario S-PROM-01 of docs/TESTING.md, on fakes.

load helpers

setup() {
  use_fixture tomcat10-pgsql
  use_state
  DIR="$BATS_TEST_TMPDIR/textfile"
  FILE="$DIR/xinit-default.prom"
  mkdir -p "$DIR"
  export FAKE_JOURNAL_UNIT="$FIXTURES/journal/thread-dumps-unit.txt"
}

# watch_at <seconds after $NOW> [xinit watch arguments...]: one run at that time, in JSON.
watch_at() {
  local offset="$1"
  shift
  XINIT_TEST_NOW=$((NOW + offset)) run --separate-stderr "$XINIT" watch --format json "$@"
}

# w <field>: a field of the "watch" member of the output.
w() { json "d['watch']['$1']"; }

# failing: from now on, XWiki does not answer.
failing() { export FAKE_CURL_EXIT=28 FAKE_CURL_ERROR="Operation timed out"; }

@test "S-PROM-01 check: --format prom prints the status and the metrics of each check" {
  conf <<<"PROM_TEXTFILE_DIR=$DIR"
  run --separate-stderr "$XINIT" check --format prom
  [ "$status" -eq 0 ]
  printf '%s\n' "$output" >"$BATS_TEST_TMPDIR/out.prom"
  prom_valid "$BATS_TEST_TMPDIR/out.prom"
  [ "$(prom "$BATS_TEST_TMPDIR/out.prom" 'xinit_status{xinit_instance="default"}')" = 0 ]
  [ "$(prom "$BATS_TEST_TMPDIR/out.prom" 'xinit_check_status{xinit_instance="default",check="http"}')" = 0 ]
  [ "$(prom "$BATS_TEST_TMPDIR/out.prom" 'xinit_check_status{xinit_instance="default",check="disk"}')" = 0 ]
  [ "$(prom "$BATS_TEST_TMPDIR/out.prom" 'xinit_http_time_seconds{xinit_instance="default"}')" = 0.250000 ]
  [ "$(prom "$BATS_TEST_TMPDIR/out.prom" 'xinit_http_code{xinit_instance="default"}')" = 200 ]
  [ "$(prom "$BATS_TEST_TMPDIR/out.prom" 'xinit_disk_free_percent{xinit_instance="default"}')" = 50 ]
  [ "$(prom "$BATS_TEST_TMPDIR/out.prom" 'xinit_process_uptime_seconds{xinit_instance="default"}')" = 86400 ]
  grep -qx "# TYPE xinit_check_status gauge" "$BATS_TEST_TMPDIR/out.prom"
  # What only `xinit watch` knows is not there.
  run ! grep -q "^xinit_watch_" "$BATS_TEST_TMPDIR/out.prom"
  # `xinit check` writes nothing.
  [ -z "$(ls -A "$DIR")" ]
}

@test "S-PROM-01 check: --format prom says a failed check with its number, and the exit code" {
  failing
  run --separate-stderr "$XINIT" check --format prom
  [ "$status" -eq 2 ]
  printf '%s\n' "$output" >"$BATS_TEST_TMPDIR/out.prom"
  prom_valid "$BATS_TEST_TMPDIR/out.prom"
  [ "$(prom "$BATS_TEST_TMPDIR/out.prom" 'xinit_status{xinit_instance="default"}')" = 2 ]
  [ "$(prom "$BATS_TEST_TMPDIR/out.prom" 'xinit_check_status{xinit_instance="default",check="http"}')" = 2 ]
  [ "$(prom "$BATS_TEST_TMPDIR/out.prom" 'xinit_check_status{xinit_instance="default",check="process"}')" = 0 ]
  # One check alone.
  run --separate-stderr "$XINIT" check --format prom disk
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "$output" | grep -c '^xinit_check_status')" = 1 ]
}

@test "S-PROM-01 watch: with PROM_TEXTFILE_DIR, each run writes the metrics of the instance" {
  conf <<<"PROM_TEXTFILE_DIR=$DIR
RESTART_AFTER=2"
  watch_at 0
  [ "$status" -eq 0 ]
  [ "$(w metrics)" = written ]
  prom_valid "$FILE"
  # The collector of node_exporter reads it as another user.
  [ "$(stat -c %a "$FILE")" = 644 ]
  [ "$(prom "$FILE" 'xinit_status{xinit_instance="default"}')" = 0 ]
  [ "$(prom "$FILE" 'xinit_check_status{xinit_instance="default",check="http"}')" = 0 ]
  [ "$(prom "$FILE" 'xinit_http_time_seconds{xinit_instance="default"}')" = 0.250000 ]
  [ "$(prom "$FILE" 'xinit_watch_last_run_timestamp_seconds{xinit_instance="default"}')" = "$NOW" ]
  [ "$(prom "$FILE" 'xinit_watch_failures{xinit_instance="default"}')" = 0 ]
  [ "$(prom "$FILE" 'xinit_watch_restarts{xinit_instance="default"}')" = 0 ]
  [ "$(prom "$FILE" 'xinit_watch_last_restart_timestamp_seconds{xinit_instance="default"}')" = 0 ]
  [ "$(prom "$FILE" 'xinit_watch_maintenance{xinit_instance="default"}')" = 0 ]
  # A failed run, then the restart.
  failing
  watch_at 60
  [ "$(w action)" = none ]
  [ "$(prom "$FILE" 'xinit_check_status{xinit_instance="default",check="http"}')" = 2 ]
  [ "$(prom "$FILE" 'xinit_watch_failures{xinit_instance="default"}')" = 1 ]
  [ "$(prom "$FILE" 'xinit_watch_last_run_timestamp_seconds{xinit_instance="default"}')" = "$((NOW + 60))" ]
  watch_at 120
  [ "$(w action)" = restart ]
  [ "$(w metrics)" = written ]
  prom_valid "$FILE"
  [ "$(prom "$FILE" 'xinit_watch_failures{xinit_instance="default"}')" = 2 ]
  [ "$(prom "$FILE" 'xinit_watch_restarts{xinit_instance="default"}')" = 1 ]
  [ "$(prom "$FILE" 'xinit_watch_last_restart_timestamp_seconds{xinit_instance="default"}')" = "$((NOW + 120))" ]
  # Nothing but the file is left in the directory.
  [ "$(ls -A "$DIR")" = "xinit-default.prom" ]
}

@test "S-PROM-01 watch: a maintenance is in the metrics" {
  conf <<<"PROM_TEXTFILE_DIR=$DIR"
  run "$XINIT" maint on --for 1h
  watch_at 60
  [ "$(prom "$FILE" 'xinit_watch_maintenance{xinit_instance="default"}')" = 1 ]
  watch_at 3660
  [ "$(prom "$FILE" 'xinit_watch_maintenance{xinit_instance="default"}')" = 0 ]
}

@test "S-PROM-01 watch: without PROM_TEXTFILE_DIR, and in a dry run, no file is written" {
  watch_at 0
  [ "$status" -eq 0 ]
  [ "$(w metrics)" = off ]
  conf <<<"PROM_TEXTFILE_DIR=$DIR"
  watch_at 60 --dry-run
  [ "$status" -eq 0 ]
  [ "$(w metrics)" = off ]
  [ -z "$(ls -A "$DIR")" ]
}

@test "S-PROM-01 watch: a file that cannot be written stops nothing, and is told once" {
  failing
  conf <<<"PROM_TEXTFILE_DIR=$DIR/missing
RESTART_AFTER=2"
  watch_at 0
  [ "$status" -eq 0 ]
  [ "$(w metrics)" = failed ]
  watch_at 60
  [ "$status" -eq 0 ]
  [ "$(w action)" = restart ]
  [ "$(w restart_ok)" = True ]
  [ "$(w metrics)" = failed ]
  [ "$(calls logger | grep -c "metrics not written: $DIR/missing is not a directory")" = 1 ]
  # Told again when it works.
  mkdir "$DIR/missing"
  watch_at 120
  [ "$(w metrics)" = written ]
  [ "$(calls logger | grep -c "metrics written again")" = 1 ]
  watch_at 180
  [ "$(calls logger | grep -c "metrics written again")" = 1 ]
}

@test "S-PROM-01 watch: root does not write in a directory of another user, and the job's user does" {
  export FAKE_DIR_OWNER=990
  conf <<<"PROM_TEXTFILE_DIR=$DIR"
  watch_at 0
  [ "$status" -eq 0 ]
  [ "$(w metrics)" = failed ]
  [ -z "$(ls -A "$DIR")" ]
  [ "$(calls logger | grep -c "metrics not written: $DIR belongs to another user")" = 1 ]
  # The user of the job, in a directory it may write in.
  FAKE_UID=990 FAKE_USER=xinit FAKE_STATE_OWNER=990:985 watch_at 60
  [ "$status" -eq 0 ]
  [ "$(w metrics)" = written ]
  prom_valid "$FILE"
}

@test "S-PROM-01 watch: a PROM_TEXTFILE_DIR that is not a path stops watch before it does anything" {
  local bad
  failing
  for bad in relative "$DIR"$'\t'"x"; do
    conf <<<"RESTART_AFTER=1
PROM_TEXTFILE_DIR=$bad"
    watch_at 0
    [ "$status" -eq 3 ] || { echo "accepted: $bad"; false; }
    [ -z "$output" ]
  done
  [ -z "$(calls systemctl | grep '^restart ' || true)" ]
  [ ! -e "$XINIT_STATE_DIR/default/state" ]
}

@test "S-PROM-01 metrics: what is not a number is no sample, and a label is escaped" {
  local lib trap
  trap="$(trap -p EXIT)"
  for lib in core config parse result metrics; do
    # shellcheck disable=SC1090  # the libraries, as bin/xinit sources them
    source "$XINIT_REPO/lib/xinit/$lib.sh"
  done
  eval "$trap"
  # shellcheck disable=SC2034  # read by the libraries
  XINIT_INSTANCE='a"b\c'
  xinit_result http warn slow "a message" time_seconds=1.5 code=200 version=18.9.0 odd-name=3
  xinit_metrics_results >"$BATS_TEST_TMPDIR/out.prom"
  prom_valid "$BATS_TEST_TMPDIR/out.prom"
  [ "$(prom "$BATS_TEST_TMPDIR/out.prom" 'xinit_check_status{xinit_instance="a\"b\\c",check="http"}')" = 1 ]
  [ "$(prom "$BATS_TEST_TMPDIR/out.prom" 'xinit_http_time_seconds{xinit_instance="a\"b\\c"}')" = 1.5 ]
  [ "$(prom "$BATS_TEST_TMPDIR/out.prom" 'xinit_http_odd_name{xinit_instance="a\"b\\c"}')" = 3 ]
  run ! grep -q "version" "$BATS_TEST_TMPDIR/out.prom"
}
