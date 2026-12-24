# shellcheck shell=bash
# Variables defined here are used by the scripts that source this file.
# shellcheck disable=SC2034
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
# What xinit does to a running XWiki: a thread dump, and a restart. Sourced, never executed.

# What the JVM wrote for the last xinit_thread_dumps, and how many dumps that holds.
XINIT_THREAD_DUMPS_TEXT=""
XINIT_THREAD_DUMPS_COUNT=0
# What the restart command said when it failed, for xinit_act_restart.
XINIT_ACT_ERROR=""

# The command that restarts XWiki, when it is not `systemctl restart <UNIT>`. It is split on
# spaces and run as is, without a shell.
xinit_config_define RESTART_CMD ""
# In a container, what xinit does to restart XWiki when there is no RESTART_CMD: nothing (no),
# or stop its JVM with a signal (signal), for what runs the container to start it again.
xinit_config_define CONTAINER_RESTART no
# How long a JVM may take to stop after SIGTERM, in seconds: then it gets SIGKILL.
XINIT_ACT_STOP_PATIENCE=60

# xinit_signal <signal name> <pid>: send a signal, with the kill command when there is one.
xinit_signal() {
  local bin
  [[ "$2" =~ ^[0-9]+$ ]] || return 1
  bin="$(type -P kill)" || bin=""
  if [ -n "$bin" ]; then
    "$bin" -s "$1" "$2" 2>/dev/null
  else
    kill -s "$1" "$2" 2>/dev/null
  fi
}

# The two things xinit does to XWiki need root. A periodic job that is not root asks for them:
# it creates a file named after the request in its runtime directory, which a systemd path unit
# watches. The unit starts `xinit act` as root, which does what the name of the file says, and
# reads nothing from it.
XINIT_ACT_REQUESTS=(thread-dump restart)

# _xinit_act_request <thread-dump|restart> <seconds to wait for the end>: ask root for it, and
# wait until it is done. Returns 1 when it is not, with the reason in XINIT_ACT_ERROR.
_xinit_act_request() {
  local request="$1" patience="$2" dir file unit state="" waited=0
  dir="$(xinit_run_dir)"
  file="$dir/request-$request"
  unit="xinit-act@$XINIT_INSTANCE.service"
  if ! xinit_dir_ensure "$dir" || ! : >"$file"; then
    XINIT_ACT_ERROR="cannot write $file"
    return 1
  fi
  # Taken: the file is gone.
  while [ -e "$file" ]; do
    if [ "$waited" -ge 15 ]; then
      rm -f -- "$file"
      XINIT_ACT_ERROR="nothing answered the request: only root can do this, through $unit, which 'xinit setup' installs"
      return 1
    fi
    sleep 1
    waited=$((waited + 1))
  done
  # Done: the unit has ended.
  waited=0
  while [ "$waited" -lt "$patience" ]; do
    state="$(xinit_systemctl_show "$unit" ActiveState)" || state=""
    case "$state" in
      activating | active | deactivating | reloading) ;;
      failed)
        XINIT_ACT_ERROR="$unit failed: see 'journalctl -u $unit'"
        return 1
        ;;
      *) return 0 ;;
    esac
    sleep 1
    waited=$((waited + 1))
  done
  XINIT_ACT_ERROR="$unit did not end in $patience seconds"
  return 1
}

# _xinit_act_is_root: this process may restart a unit and signal its JVM itself.
_xinit_act_is_root() { [ "$(id -u)" = 0 ]; }

# xinit_act_thread_dump_signal: ask the JVM for a thread dump, which it writes to its output.
# In a container no unit acts for a user who is not root: the signal is sent, and reaches the
# JVM of the same user.
xinit_act_thread_dump_signal() {
  if _xinit_act_is_root || [ "${XINIT_LAYOUT[PROFILE]-}" = container ]; then
    xinit_signal QUIT "${XINIT_LAYOUT[JVM_PID]-}"
  else
    _xinit_act_request thread-dump 30
  fi
}

# xinit_act_restart_config: check CONTAINER_RESTART. Returns 1 with the reason in
# XINIT_ACT_ERROR.
xinit_act_restart_config() {
  case "${XINIT_CFG[CONTAINER_RESTART]-}" in
    no | signal) return 0 ;;
  esac
  XINIT_ACT_ERROR="CONTAINER_RESTART is no or signal: ${XINIT_CFG[CONTAINER_RESTART]-}"
  return 1
}

# xinit_act_can_restart: xinit has a way to restart XWiki. In a container it has none, unless
# it was given one: starting a container is up to what runs it.
xinit_act_can_restart() {
  [ "${XINIT_LAYOUT[PROFILE]-}" = container ] || return 0
  [ -n "${XINIT_CFG[RESTART_CMD]-}" ] || [ "${XINIT_CFG[CONTAINER_RESTART]-}" = signal ]
}

# _xinit_act_restart_signal: stop the JVM of XWiki with a signal. Its container ends with it,
# and what runs the container starts it again: xinit does not. Returns 1 when the JVM is still
# there, with the reason in XINIT_ACT_ERROR.
_xinit_act_restart_signal() {
  local pid="${XINIT_LAYOUT[JVM_PID]-}" waited=0 now_pid pid_file named
  if [ -z "$pid" ]; then
    XINIT_ACT_ERROR="there is no JVM to stop: starting XWiki is up to what runs its container"
    return 1
  fi
  # The report took its time. A JVM that ended meanwhile was not stopped by xinit, and whatever
  # has its number now gets no signal.
  now_pid="$(xinit_jvm_pid)" || now_pid=""
  if [ "$now_pid" != "$pid" ]; then
    XINIT_ACT_ERROR="the JVM, process $pid, ended before xinit stopped it: starting XWiki is up to what runs its container"
    return 1
  fi
  if [ "$pid" = "${_XINIT_CONTAINER_PID-}" ] && [ "${_XINIT_CONTAINER_PID_SURE-true}" = false ]; then
    # Unless the administrator named it.
    pid_file="${XINIT_ROOT:-}${XINIT_CFG[PID_FILE]-}"
    named=""
    if [ -n "${XINIT_CFG[PID_FILE]-}" ] && [ -r "$pid_file" ]; then
      read -r named <"$pid_file" || true
    fi
    if [ "$named" != "$pid" ]; then
      XINIT_ACT_ERROR="nothing tells that the JVM, process $pid, is the one of this container: it gets no signal. Name it with PID_FILE"
      return 1
    fi
  fi
  if ! xinit_signal TERM "$pid"; then
    XINIT_ACT_ERROR="the JVM, process $pid, takes no signal from here: xinit has to be root, or the user of the JVM, where it sees its processes"
    return 1
  fi
  # A stopped process takes SIGTERM once it continues only: systemd sends both too.
  xinit_signal CONT "$pid" || true
  while xinit_signal 0 "$pid"; do
    if [ "$waited" -ge "$XINIT_ACT_STOP_PATIENCE" ]; then
      now_pid="$(xinit_jvm_pid)" || now_pid=""
      [ "$now_pid" = "$pid" ] || return 0
      xinit_signal KILL "$pid" || true
      sleep 2
      xinit_signal 0 "$pid" || return 0
      # The first process of a PID namespace takes no SIGKILL from inside it.
      XINIT_ACT_ERROR="the JVM, process $pid, did not stop in ${XINIT_ACT_STOP_PATIENCE}s after SIGTERM, and SIGKILL does not end it"
      return 1
    fi
    sleep 1
    waited=$((waited + 1))
  done
  return 0
}

# xinit_act_restart: restart XWiki. A job that is not root asks root for it. Returns 1 when that
# fails, with the reason in XINIT_ACT_ERROR.
xinit_act_restart() {
  local cmd="${XINIT_CFG[RESTART_CMD]-}" unit="${XINIT_LAYOUT[UNIT]-}" argv=() rc=0
  local container=false
  XINIT_ACT_ERROR=""
  [ "${XINIT_LAYOUT[PROFILE]-}" != container ] || container=true
  # In a container no unit acts for a user who is not root: what is done is done from here.
  if ! _xinit_act_is_root && [ "$container" = false ]; then
    # The watch unit waits 15 minutes in all: the thread dump and this have to fit.
    _xinit_act_request restart 540
    return $?
  fi
  if [ -n "$cmd" ]; then
    read -r -a argv < <(printf '%s\n' "$cmd")
    if [ "${#argv[@]}" -eq 0 ]; then
      XINIT_ACT_ERROR="RESTART_CMD is empty"
      return 1
    fi
    # Its output is not read, and it does not get the lock: a command that leaves a process
    # behind, as a start script does, would otherwise keep this run waiting, and the lock held.
    if [ -n "$XINIT_LOCK_FD" ]; then
      "${argv[@]}" </dev/null >/dev/null 2>&1 {XINIT_LOCK_FD}>&- || rc=$?
    else
      "${argv[@]}" </dev/null >/dev/null 2>&1 || rc=$?
    fi
    [ "$rc" -eq 0 ] && return 0
    XINIT_ACT_ERROR="RESTART_CMD (${argv[0]}) failed with status $rc"
    return 1
  fi
  if [ "$container" = true ]; then
    if [ "${XINIT_CFG[CONTAINER_RESTART]-}" != signal ]; then
      XINIT_ACT_ERROR="in a container xinit restarts nothing, unless CONTAINER_RESTART is signal or RESTART_CMD is set"
      return 1
    fi
    _xinit_act_restart_signal
    return $?
  fi
  if [ -z "$unit" ]; then
    XINIT_ACT_ERROR="neither UNIT nor RESTART_CMD is known: nothing to restart XWiki with"
    return 1
  fi
  XINIT_ACT_ERROR="$(systemctl restart -- "$unit" 2>&1 >/dev/null)" || rc=$?
  [ "$rc" -eq 0 ] && return 0
  XINIT_ACT_ERROR="systemctl failed with status $rc${XINIT_ACT_ERROR:+: ${XINIT_ACT_ERROR%%$'\n'*}}"
  return 1
}

# How long a tool may take to give one thread dump, in seconds: a frozen JVM never answers.
XINIT_THREAD_DUMP_PATIENCE=15
# The tools that can ask the JVM for a thread dump, for _xinit_thread_dump_tools.
XINIT_THREAD_DUMP_TOOLS=()

# _xinit_thread_dump_tools <pid>: put in XINIT_THREAD_DUMP_TOOLS the tools that print a thread
# dump of the JVM themselves, and that this user can use on it: jattach, which root can use on
# the JVM of any user, then jcmd, which only the user of the JVM can use.
_xinit_thread_dump_tools() {
  local me owner
  XINIT_THREAD_DUMP_TOOLS=()
  me="$(id -u 2>/dev/null)" || return 0
  owner="$(stat -c '%u' -- "${XINIT_ROOT:-}/proc/$1" 2>/dev/null)" || owner=""
  if command -v jattach >/dev/null 2>&1 && { [ "$me" = 0 ] || [ "$me" = "$owner" ]; }; then
    XINIT_THREAD_DUMP_TOOLS+=(jattach)
  fi
  if command -v jcmd >/dev/null 2>&1 && [ "$me" = "$owner" ]; then
    XINIT_THREAD_DUMP_TOOLS+=(jcmd)
  fi
  return 0
}

# _xinit_thread_dump_ask <tool> <pid>: print one thread dump of the JVM. Returns 1 when the tool
# gave none.
_xinit_thread_dump_ask() {
  local out=""
  case "$1" in
    jattach) out="$(timeout "$XINIT_THREAD_DUMP_PATIENCE" jattach "$2" threaddump 2>/dev/null)" || return 1 ;;
    jcmd) out="$(timeout "$XINIT_THREAD_DUMP_PATIENCE" jcmd "$2" Thread.print 2>/dev/null)" || return 1 ;;
    *) return 1 ;;
  esac
  [[ $'\n'"$out" == *$'\n'"Full thread dump "* ]] || return 1
  printf '%s\n' "$out"
}

# _xinit_thread_dumps_tool <count> <seconds between two> <pid>: take the thread dumps with the
# first tool of XINIT_THREAD_DUMP_TOOLS that gives one. Returns 1 when none does.
_xinit_thread_dumps_tool() {
  local count="$1" interval="$2" pid="$3" tool="" candidate out text="" got=0
  while [ "$got" -lt "$count" ]; do
    [ "$got" -eq 0 ] || sleep "$interval"
    out=""
    if [ -n "$tool" ]; then
      out="$(_xinit_thread_dump_ask "$tool" "$pid")" || out=""
    else
      for candidate in "${XINIT_THREAD_DUMP_TOOLS[@]}"; do
        if out="$(_xinit_thread_dump_ask "$candidate" "$pid")"; then
          tool="$candidate"
          break
        fi
        out=""
      done
    fi
    [ -n "$out" ] || break
    text+="$out"$'\n'
    got=$((got + 1))
  done
  [ "$got" -gt 0 ] || return 1
  # What a tool says of itself is not a part of a dump.
  XINIT_THREAD_DUMPS_TEXT="$(printf '%s' "$text" | grep -v -x -e 'Connected to remote JVM' \
    -e 'JVM response code = 0' -e '[0-9][0-9]*:')" || XINIT_THREAD_DUMPS_TEXT="$text"
  XINIT_THREAD_DUMPS_COUNT="$got"
  return 0
}

# _xinit_thread_dumps_blind <count> <seconds between two>: ask the JVM with a signal for dumps
# that cannot be read: the JVM of a container writes them to the output of the container.
# Always returns 1, with what was done in XINIT_ACT_ERROR.
_xinit_thread_dumps_blind() {
  local count="$1" interval="$2" sent=0
  while [ "$sent" -lt "$count" ]; do
    [ "$sent" -eq 0 ] || sleep "$interval"
    xinit_act_thread_dump_signal || break
    sent=$((sent + 1))
  done
  if [ "$sent" -eq 0 ]; then
    XINIT_ACT_ERROR="the JVM could not be sent a signal${XINIT_ACT_ERROR:+: $XINIT_ACT_ERROR}"
  else
    XINIT_ACT_ERROR="the JVM was asked $sent times with a signal, and wrote its thread dumps to the output of its container, which xinit cannot read (see 'docker logs' or 'kubectl logs'). With jattach beside xinit, they are in the report"
  fi
  return 1
}

# _xinit_jvm_output <LOG_SOURCE> <mark>: put in XINIT_JOURNAL_OUTPUT what the JVM wrote since
# the mark: a time for the journal, a size for a file. Returns 1 when that cannot be read, with
# the reason in XINIT_ACT_ERROR.
_xinit_jvm_output() {
  local file
  case "$1" in
    journal:*)
      _xinit_journal -u "${1#journal:}" --since "@$2" && return 0
      XINIT_ACT_ERROR="the journal cannot be read: $XINIT_JOURNAL_ERROR"
      ;;
    *)
      file="${XINIT_ROOT:-}$XINIT_INSTALL_PREFIX${1#file:}"
      XINIT_JOURNAL_OUTPUT="$(xinit_logfile_tail "$file" -c "+$(($2 + 1))")" && return 0
      XINIT_ACT_ERROR="the log file ${1#file:} cannot be read"
      ;;
  esac
  return 1
}

# xinit_thread_dumps <count> <seconds between two>: ask the JVM for thread dumps, and read them
# into XINIT_THREAD_DUMPS_TEXT, with their number in XINIT_THREAD_DUMPS_COUNT. Returns 1 when
# there is no dump, with the reason in XINIT_ACT_ERROR.
#
# jattach or jcmd give the dumps themselves, when one is installed and may ask this JVM. The
# JVM of the packages has neither: it is asked with a signal, and answers in its output, which
# is read from the journal or from the log file. In a container that output is out of reach.
xinit_thread_dumps() {
  local count="$1" interval="$2" source="${XINIT_LAYOUT[LOG_SOURCE]-}" mark try shown got=0
  local pid="${XINIT_LAYOUT[JVM_PID]-}" where
  XINIT_THREAD_DUMPS_TEXT=""
  XINIT_THREAD_DUMPS_COUNT=0
  XINIT_ACT_ERROR=""
  if [ -z "$pid" ]; then
    XINIT_ACT_ERROR="no JVM is running"
    return 1
  fi
  _xinit_thread_dump_tools "$pid"
  if [ "${#XINIT_THREAD_DUMP_TOOLS[@]}" -gt 0 ] &&
    _xinit_thread_dumps_tool "$count" "$interval" "$pid"; then
    return 0
  fi
  if [ "${XINIT_LAYOUT[PROFILE]-}" = container ]; then
    _xinit_thread_dumps_blind "$count" "$interval"
    return 1
  fi
  case "$source" in
    journal:*)
      where=""
      # The real time, also in a test that sets the clock: the journal has no other.
      mark="$EPOCHSECONDS"
      ;;
    file:/*)
      where=" in ${source#file:}"
      # What the file holds already is not an answer.
      mark="$(stat -c '%s' -- "${XINIT_ROOT:-}$XINIT_INSTALL_PREFIX${source#file:}" 2>/dev/null)" || mark=""
      if [[ ! "$mark" =~ ^[0-9]+$ ]]; then
        XINIT_ACT_ERROR="the log file ${source#file:} cannot be read"
        return 1
      fi
      ;;
    *)
      XINIT_ACT_ERROR="the JVM's output is read from the systemd journal or from a log file, and LOG_SOURCE names none"
      return 1
      ;;
  esac
  while [ "$got" -lt "$count" ]; do
    [ "$got" -eq 0 ] || sleep "$interval"
    if ! xinit_act_thread_dump_signal; then
      XINIT_ACT_ERROR="the JVM could not be sent a signal${XINIT_ACT_ERROR:+: $XINIT_ACT_ERROR}"
      break
    fi
    # A dump takes a moment to be written. A JVM that does not write one will not write the
    # next either: it is not asked again.
    shown=0
    for try in 1 2 3 4 5 6 7 8 9 10; do
      sleep 1
      _xinit_jvm_output "$source" "$mark" || return 1
      shown="$(printf '%s\n' "$XINIT_JOURNAL_OUTPUT" | grep -c '^Full thread dump ')" || shown=0
      [ "$shown" -le "$got" ] || break
    done
    if [ "$shown" -le "$got" ]; then
      XINIT_ACT_ERROR="the JVM wrote no thread dump$where"
      break
    fi
    got=$((got + 1))
  done
  [ "$got" -gt 0 ] || return 1
  # The last one shows: leave it one more second to end.
  sleep 1
  _xinit_jvm_output "$source" "$mark" || return 1
  XINIT_THREAD_DUMPS_TEXT="$XINIT_JOURNAL_OUTPUT"
  XINIT_THREAD_DUMPS_COUNT="$got"
  XINIT_ACT_ERROR=""
  return 0
}

# xinit_cmd_act: the `xinit act` command, which the path unit starts as root. It does what the
# request files of the periodic job ask for, and nothing else: their content is never read.
xinit_cmd_act() {
  local dir request file rc=0 pid
  [ $# -eq 0 ] || xinit_die "act: unexpected argument $1" "$XINIT_EXIT_USAGE"
  [ "$(id -u)" = 0 ] || xinit_die "act: only root can do this"
  dir="$(xinit_run_dir)"
  if ! xinit_layout_resolve && [ -z "${XINIT_LAYOUT[UNIT]-}${XINIT_CFG[RESTART_CMD]-}" ]; then
    # Nothing can be done, and the requests must not start this again and again.
    for request in "${XINIT_ACT_REQUESTS[@]}"; do
      rm -f -- "$dir/request-$request"
    done
    xinit_die "act: no XWiki installation is known for the instance $XINIT_INSTANCE"
  fi
  for request in "${XINIT_ACT_REQUESTS[@]}"; do
    file="$dir/request-$request"
    # Also a link that leads nowhere: what counts is the name.
    [ -e "$file" ] || [ -L "$file" ] || continue
    rm -f -- "$file" || xinit_die "act: cannot remove $file"
    case "$request" in
      thread-dump)
        pid="${XINIT_LAYOUT[JVM_PID]-}"
        if [ -n "$pid" ] && xinit_signal QUIT "$pid"; then
          xinit_log_journal "asked the JVM $pid for a thread dump, on request"
        else
          xinit_log_journal "no thread dump: no JVM to ask"
        fi
        ;;
      restart)
        xinit_log_journal "restarting ${XINIT_LAYOUT[UNIT]:-XWiki}, on request"
        if ! xinit_act_restart; then
          xinit_log_journal "the restart failed: $XINIT_ACT_ERROR"
          xinit_log error "the restart failed: $XINIT_ACT_ERROR"
          rc="$XINIT_EXIT_UNKNOWN"
        fi
        ;;
    esac
  done
  return "$rc"
}
