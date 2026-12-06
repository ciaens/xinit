# shellcheck shell=bash
# ---------------------------------------------------------------------------
# See the NOTICE file distributed with this work for additional
# information regarding copyright ownership.
#
# This is free software; you can redistribute it and/or modify it
# under the terms of the GNU Lesser General Public License as
# published by the Free Software Foundation; either version 2.1 of
# the License, or (at your option) any later version.
#
# This software is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU
# Lesser General Public License for more details.
#
# You should have received a copy of the GNU Lesser General Public
# License along with this software; if not, write to the Free
# Software Foundation, Inc., 51 Franklin St, Fifth Floor, Boston, MA
# 02110-1301 USA, or see the FSF site: http://www.fsf.org.
# ---------------------------------------------------------------------------
# Metrics: the results of the checks in the text format of Prometheus. Sourced, never executed.
#
# `xinit check --format prom` prints them. With PROM_TEXTFILE_DIR set, `xinit watch` writes them
# after each run in <PROM_TEXTFILE_DIR>/xinit-<instance>.prom, where the textfile collector of
# node_exporter reads them.

# The directory the textfile collector of node_exporter reads. Empty: no file is written.
xinit_config_define PROM_TEXTFILE_DIR ""

# DIR (the directory, once xinit_metrics_config has read it), ERROR (why a file was not written),
# TMP (the file being written).
declare -gA XINIT_METRICS=()

# xinit_metrics_config: read the configuration of the metrics. Returns 1 when a value is wrong,
# with the reason in XINIT_METRICS[ERROR].
xinit_metrics_config() {
  local dir="${XINIT_CFG[PROM_TEXTFILE_DIR]-}"
  XINIT_METRICS=([DIR]="" [ERROR]="" [TMP]="")
  [ -n "$dir" ] || return 0
  if [[ "$dir" != /* || "$dir" == *[[:cntrl:]]* ]]; then
    XINIT_METRICS[ERROR]="PROM_TEXTFILE_DIR has to be the path of a directory, from /: $(xinit_state_text "$dir" 200)"
    return 1
  fi
  XINIT_METRICS[DIR]="${dir%/}"
}

# _xinit_metrics_label <text>: print it as the value of a label holds it.
_xinit_metrics_label() {
  local text="$1"
  # Quoted replacements: bash 5.2 otherwise reads & in a replacement as "the matched text".
  local bs='\\' dq='\"' nl='\n'
  text="${text//\\/"$bs"}"
  text="${text//\"/"$dq"}"
  printf '%s\n' "${text//$'\n'/"$nl"}"
}

# xinit_metrics_family <name> <help>: print the two lines that come before the samples of a
# metric. Each of xinit's is a gauge: a value that goes up and down.
xinit_metrics_family() {
  printf '# HELP %s %s\n# TYPE %s gauge\n' "$1" "$2" "$1"
}

# xinit_metrics_results: print the results of the checks: the overall status, the status of each
# check, and each of their metrics that is a number, as xinit_<check>_<metric>.
xinit_metrics_results() {
  local i metric name instance check
  local re_number='^-?(0|[1-9][0-9]*)(\.[0-9]+)?$'
  local -A seen=()
  instance="$(_xinit_metrics_label "$XINIT_INSTANCE")"
  xinit_metrics_family xinit_status "The worst status of the checks: 0 ok, 1 warn, 2 crit, 3 unknown."
  printf 'xinit_status{xinit_instance="%s"} %s\n' "$instance" \
    "$(xinit_status_exit_code "$(xinit_results_status)")"
  [ "${#XINIT_RESULT_CHECK[@]}" -gt 0 ] || return 0
  xinit_metrics_family xinit_check_status "The status of a check: 0 ok, 1 warn, 2 crit, 3 unknown."
  for i in "${!XINIT_RESULT_CHECK[@]}"; do
    check="${XINIT_RESULT_CHECK[$i]}"
    [ -z "${seen[status $check]-}" ] || continue
    seen[status $check]=1
    printf 'xinit_check_status{xinit_instance="%s",check="%s"} %s\n' "$instance" \
      "$(_xinit_metrics_label "$check")" "$(xinit_status_exit_code "${XINIT_RESULT_STATUS[$i]}")"
  done
  for i in "${!XINIT_RESULT_CHECK[@]}"; do
    check="${XINIT_RESULT_CHECK[$i]}"
    for metric in ${XINIT_RESULT_METRICS[$i]}; do
      [[ "${metric#*=}" =~ $re_number ]] || continue
      name="xinit_${check}_${metric%%=*}"
      name="${name//[^A-Za-z0-9_]/_}"
      [ -z "${seen[$name]-}" ] || continue
      seen[$name]=1
      xinit_metrics_family "$name" "The ${metric%%=*} of the $check check."
      printf '%s{xinit_instance="%s"} %s\n' "$name" "$instance" "${metric#*=}"
    done
  done
}

# _xinit_metrics_cleanup: remove the file that was being written, if there is one.
_xinit_metrics_cleanup() {
  local tmp="${XINIT_METRICS[TMP]-}"
  XINIT_METRICS[TMP]=""
  case "$tmp" in
    */.xinit-*.prom.*) rm -f -- "$tmp" ;;
  esac
  return 0
}

# xinit_metrics_write <text>: write the metrics of this instance in PROM_TEXTFILE_DIR, under
# another name first: the collector never reads half a file. Returns 1 when that fails, with the
# reason in XINIT_METRICS[ERROR]: it never ends xinit.
xinit_metrics_write() {
  local dir="${XINIT_METRICS[DIR]-}" name file tmp owner
  XINIT_METRICS[ERROR]=""
  name="$(xinit_state_text "$dir" 200)"
  if [ ! -d "$dir" ]; then
    XINIT_METRICS[ERROR]="$name is not a directory"
    return 1
  fi
  # Root writes nothing in a directory that belongs to another user.
  if [ "$(id -u)" = 0 ]; then
    owner="$(stat -L -c '%u' -- "$dir" 2>/dev/null)" || owner=""
    if [ "$owner" != 0 ]; then
      XINIT_METRICS[ERROR]="$name belongs to another user: root does not write there"
      return 1
    fi
  fi
  file="$dir/xinit-$XINIT_INSTANCE.prom"
  # The collector reads the files that end with .prom only. mktemp creates this one for its
  # owner only.
  if ! tmp="$(mktemp -- "$dir/.xinit-$XINIT_INSTANCE.prom.XXXXXX" 2>/dev/null)"; then
    XINIT_METRICS[ERROR]="cannot write in $name"
    return 1
  fi
  XINIT_METRICS[TMP]="$tmp"
  xinit_on_exit _xinit_metrics_cleanup
  # Readable by all once it is whole: the collector runs as another user, and the metrics hold
  # no secret.
  if printf '%s\n' "$1" >"$tmp" && chmod 644 -- "$tmp" && mv -f -- "$tmp" "$file"; then
    XINIT_METRICS[TMP]=""
    return 0
  fi
  _xinit_metrics_cleanup
  XINIT_METRICS[ERROR]="cannot write $(xinit_state_text "$file" 200)"
  return 1
}
