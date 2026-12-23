# shellcheck shell=bash
# xinit run: `xinit watch` again and again, where no systemd timer runs it: in a container.
#
# Each run is a process of its own: one that fails does not end the loop. What a run would
# record in the system log goes to the error output, which is the log of a container, and a
# run that finds XWiki healthy says nothing.

# How long xinit run waits between two runs of xinit watch.
xinit_config_define RUN_INTERVAL 1min

# Set by a signal: the loop ends after the run in progress.
XINIT_RUN_STOP=false
# The process the loop waits for between two runs, empty when there is none.
XINIT_RUN_SLEEP=""

# _xinit_run_stop: SIGTERM or SIGINT was received.
_xinit_run_stop() {
  XINIT_RUN_STOP=true
  [ -z "$XINIT_RUN_SLEEP" ] || xinit_signal TERM "$XINIT_RUN_SLEEP" || true
}

# xinit_cmd_run [--count N]: the `xinit run` command. It ends with SIGTERM or SIGINT, and exits 0
# then. With --count it ends after N runs, with the status of the last one.
xinit_cmd_run() {
  local count=0 runs=0 interval override rc=0 child args=()
  while [ $# -gt 0 ]; do
    case "$1" in
      --count)
        [ $# -ge 2 ] || xinit_die "--count needs a number" "$XINIT_EXIT_USAGE"
        count="$2"
        shift 2
        ;;
      --count=*) count="${1#--count=}" && shift ;;
      *) xinit_die "run: unexpected argument $1" "$XINIT_EXIT_USAGE" ;;
    esac
  done
  [[ "$count" =~ ^[0-9]{1,9}$ ]] || xinit_die "--count needs a number: $count" "$XINIT_EXIT_USAGE"
  count=$((10#$count))
  interval="$(xinit_duration_seconds "${XINIT_CFG[RUN_INTERVAL]-}")" && [ "$interval" -ge 1 ] ||
    xinit_die "RUN_INTERVAL is not a duration of a second or more: ${XINIT_CFG[RUN_INTERVAL]-}"

  # Each run reads the configuration again: only what this command line set is passed on.
  args=(-i "$XINIT_INSTANCE")
  for override in "${XINIT_CLI_OVERRIDES[@]}"; do
    args+=(-o "$override")
  done
  export XINIT_JOURNAL=stderr
  trap _xinit_run_stop TERM INT
  xinit_log_journal "watching XWiki every $(xinit_duration_text "$interval")"
  while :; do
    rc=0
    # In the background, so that a signal is seen at once; the run is left to end.
    "$XINIT_SELF" "${args[@]}" watch </dev/null >/dev/null &
    child=$!
    while :; do
      rc=0
      wait "$child" || rc=$?
      # More than 128 is also what wait says when a signal interrupted it.
      [ "$rc" -gt 128 ] && xinit_signal 0 "$child" || break
    done
    [ "$rc" -eq 0 ] || [ "$XINIT_RUN_STOP" = true ] ||
      xinit_log_journal "a run of xinit watch ended with status $rc"
    runs=$((runs + 1))
    if [ "$count" -gt 0 ] && [ "$runs" -ge "$count" ]; then
      return "$rc"
    fi
    [ "$XINIT_RUN_STOP" = false ] || break
    sleep "$interval" &
    XINIT_RUN_SLEEP=$!
    wait "$XINIT_RUN_SLEEP" || true
    XINIT_RUN_SLEEP=""
    [ "$XINIT_RUN_STOP" = false ] || break
  done
  xinit_log_journal "stopped"
  return 0
}
