#!/usr/bin/env bats
# The metrics on a real installation, run by root: `xinit check --format prom`, and the file
# that `xinit watch` writes for the textfile collector of node_exporter. Scenario S-PROM-01 of
# docs/TESTING.md.

load helpers

XT_PROM_DIR=/root/xinit-test-prom

setup_file() {
  wait_healthy 300
  install_fault_page
  XT_START="$(date +%s)"
  export XT_START
}

setup() {
  xinit_conf
  in_env rm -rf /var/lib/xinit /run/xinit "$XT_PROM_DIR"
  in_env mkdir -m 755 "$XT_PROM_DIR"
}

teardown() {
  heal_all
  in_env rm -rf /var/lib/xinit /run/xinit "$XT_PROM_DIR"
  wait_healthy 300
}

# The options that make the results depend on XWiki alone (see 50-watch.bats).
options() {
  printf '%s\n' -o DISK_WARN=1 -o DISK_CRIT=0 -o STARTUP_GRACE=0 -o HTTP_TIMEOUT=5 \
    -o "OOM_WINDOW=$(($(date +%s) - XT_START + 1))"
}

# watch [args...]: `xinit watch --format json`, with these options and the directory of the test.
watch() {
  local args=()
  mapfile -t args < <(options)
  xinit watch --format json "${args[@]}" -o "PROM_TEXTFILE_DIR=$XT_PROM_DIR" "$@"
}

# w <field>: a field of the "watch" member of the output.
w() { json "d['watch']['$1']"; }

# file: the metrics that watch wrote.
file() { in_env cat "$XT_PROM_DIR/xinit-default.prom"; }

@test "S-PROM-01 check --format prom prints the results in the format of Prometheus, and writes nothing" {
  local args=()
  mapfile -t args < <(options)
  xinit check --format prom "${args[@]}" -o "PROM_TEXTFILE_DIR=$XT_PROM_DIR"
  printf '%s\n' "$output" | prom_valid
  # The exit code is the overall status, as in the other formats.
  [ "$status" -eq "$(printf '%s\n' "$output" | prom 'xinit_status{xinit_instance="default"}')" ]
  [ "$(printf '%s\n' "$output" | prom 'xinit_check_status{xinit_instance="default",check="http"}')" = 0 ]
  [ "$(printf '%s\n' "$output" | prom 'xinit_check_status{xinit_instance="default",check="process"}')" = 0 ]
  [ "$(printf '%s\n' "$output" | prom 'xinit_http_code{xinit_instance="default"}')" = 200 ]
  [[ "$(printf '%s\n' "$output" | prom 'xinit_http_time_seconds{xinit_instance="default"}')" =~ ^[0-9]+\.[0-9]+$ ]]
  [[ "$(printf '%s\n' "$output" | prom 'xinit_disk_free_bytes{xinit_instance="default"}')" =~ ^[0-9]+$ ]]
  [ -z "$(in_env ls -A "$XT_PROM_DIR")" ]
}

@test "S-PROM-01 watch writes the metrics of each run, for another user to read" {
  local start last
  start="$(date +%s)"
  watch
  [ "$status" -eq 0 ]
  [ "$(w metrics)" = written ]
  file | prom_valid
  [ "$(in_env stat -c '%U %a' "$XT_PROM_DIR/xinit-default.prom")" = "root 644" ]
  [ "$(in_env ls -A "$XT_PROM_DIR")" = "xinit-default.prom" ]
  [ "$(file | prom 'xinit_check_status{xinit_instance="default",check="http"}')" = 0 ]
  [ "$(file | prom 'xinit_watch_failures{xinit_instance="default"}')" = 0 ]
  [ "$(file | prom 'xinit_watch_maintenance{xinit_instance="default"}')" = 0 ]
  last="$(file | prom 'xinit_watch_last_run_timestamp_seconds{xinit_instance="default"}')"
  [ "$last" -ge "$start" ] && [ "$last" -le "$(date +%s)" ]
  # The tool of Prometheus agrees, where the image has it.
  if in_env_sh "command -v promtool >/dev/null"; then
    in_env_sh "promtool check metrics <$XT_PROM_DIR/xinit-default.prom"
  fi
  # A failed run, which is not yet a restart, and a maintenance.
  xinit maint on --for 10m
  [ "$status" -eq 0 ]
  watch -o RESTART_AFTER=3 -o "HTTP_PATH=$(fault_url 'action=status&code=503')"
  [ "$status" -eq 0 ]
  [ "$(w action)" = none ]
  file | prom_valid
  [ "$(file | prom 'xinit_check_status{xinit_instance="default",check="http"}')" = 2 ]
  [ "$(file | prom 'xinit_status{xinit_instance="default"}')" = 2 ]
  [ "$(file | prom 'xinit_http_code{xinit_instance="default"}')" = 503 ]
  [ "$(file | prom 'xinit_watch_failures{xinit_instance="default"}')" = 1 ]
  [ "$(file | prom 'xinit_watch_maintenance{xinit_instance="default"}')" = 1 ]
}

@test "S-PROM-01 watch: root writes no metrics in a directory of another user, and goes on" {
  local start
  start="$(date +%s)"
  in_env chown nobody "$XT_PROM_DIR"
  watch
  [ "$status" -eq 0 ]
  [ "$(w reason)" = healthy ]
  [ "$(w metrics)" = failed ]
  [ -z "$(in_env ls -A "$XT_PROM_DIR")" ]
  # Told once, not at each run.
  watch
  [ "$(w metrics)" = failed ]
  [ "$(in_env_sh "journalctl -t xinit --since @$start -o cat | grep -c 'metrics not written: $XT_PROM_DIR belongs to another user'")" = 1 ]
}
