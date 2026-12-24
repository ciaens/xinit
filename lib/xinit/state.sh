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
# `xinit check`: run the read-only checks on one instance. Sourced, never executed.
# What xinit remembers and locks, for one instance. Sourced, never executed.
#
#   <STATE_DIR>/<instance>/   what has to survive a reboot: the maintenance, the failure counters;
#   <RUN_DIR>/<instance>/     what does not: the lock.
#
# A state file holds one KEY=value per line, the value running to the end of the line. It is
# parsed, never sourced. It is replaced in one rename, so a reader never sees half of it.

# Where the state of every instance is kept.
xinit_config_define STATE_DIR /var/lib/xinit
# Where the locks of every instance are kept.
xinit_config_define RUN_DIR /run/xinit

# The file descriptor of the lock, once xinit_lock_acquire has it.
XINIT_LOCK_FD=""

# xinit_now: print the time, in seconds since the epoch. XINIT_TEST_NOW replaces the clock, for
# the tests.
xinit_now() {
  local now="${XINIT_TEST_NOW:-$EPOCHSECONDS}"
  [[ "$now" =~ ^[0-9]{1,12}$ ]] || xinit_die "XINIT_TEST_NOW is not a time: $now"
  printf '%s\n' "$((10#$now))"
}

# xinit_duration_seconds <duration>: print a duration in seconds. A duration is a number of
# seconds (90), or numbers with a unit: s or sec, m or min, h, d (15min, 2h, 1h30m). Returns 1
# when it is not a duration.
xinit_duration_seconds() {
  local text="$1" total=0 n factor
  local re='^([0-9]{1,9})(sec|s|min|m|h|d)?(.*)$'
  [ -n "$text" ] || return 1
  while [ -n "$text" ]; do
    [[ "$text" =~ $re ]] || return 1
    n="${BASH_REMATCH[1]}"
    text="${BASH_REMATCH[3]}"
    case "${BASH_REMATCH[2]}" in
      m | min) factor=60 ;;
      h) factor=3600 ;;
      d) factor=86400 ;;
      s | sec) factor=1 ;;
      *)
        # A number without a unit is the last one: more digits after it are one long number.
        [ -z "$text" ] || return 1
        factor=1
        ;;
    esac
    total=$((total + 10#$n * factor))
  done
  printf '%s\n' "$total"
}

# xinit_duration_text <seconds>: print a duration for a reader, with its two largest units
# (1h59m, 2d3h, 45s).
xinit_duration_text() {
  local seconds="$1" out="" count=0 unit size
  for unit in d:86400 h:3600 m:60 s:1; do
    size="${unit#*:}"
    if [ "$seconds" -ge "$size" ] && [ "$count" -lt 2 ]; then
      out+="$((seconds / size))${unit%%:*}"
      seconds=$((seconds % size))
      count=$((count + 1))
    elif [ "$count" -gt 0 ]; then
      # Only two units that follow each other: 1d5s says less than 1d0h.
      break
    fi
  done
  printf '%s\n' "${out:-0s}"
}

# _xinit_instance_dir <KEY>: print the directory of this instance under STATE_DIR or RUN_DIR.
_xinit_instance_dir() {
  local top="${XINIT_CFG[$1]-}"
  [[ "$top" == /* ]] || xinit_die "$1 has to be an absolute path: $top"
  while [ "${#top}" -gt 1 ] && [ "${top%/}" != "$top" ]; do
    top="${top%/}"
  done
  printf '%s/%s\n' "${top%/}" "$XINIT_INSTANCE"
}

# xinit_state_dir: print the state directory of this instance.
xinit_state_dir() { _xinit_instance_dir STATE_DIR; }

# xinit_run_dir: print the runtime directory of this instance.
xinit_run_dir() { _xinit_instance_dir RUN_DIR; }

# xinit_dir_ensure <directory>: create it, for its owner only. The directories above it are for
# everyone to enter: the one of all the instances is shared with the user of the periodic job.
# Returns 1 when that fails.
xinit_dir_ensure() {
  [ -d "$1" ] && return 0
  (umask 022 && mkdir -p -- "${1%/*}" && umask 077 && mkdir -- "$1") 2>/dev/null || [ -d "$1" ]
}

# xinit_state_is_mine: STATE_DIR does not exist yet, or belongs to this user. Root only looks at
# the owner: a state it does not own is one it must not write in.
xinit_state_is_mine() {
  local top="${XINIT_CFG[STATE_DIR]-}" uid
  [ -d "$top" ] || return 0
  [ "$(id -u)" = 0 ] || return 0
  uid="$(stat -c '%u' -- "$top" 2>/dev/null)" || return 0
  [ "$uid" = 0 ]
}

# XINIT_STATE_OWNER: the user and the group STATE_DIR belongs to, for xinit_state_owner.
XINIT_STATE_OWNER_UID=""
XINIT_STATE_OWNER_GID=""

# xinit_state_owner: this is root, and STATE_DIR belongs to another user, as it does once the
# periodic job runs as its own user: set XINIT_STATE_OWNER_UID and _GID. Returns 1 otherwise.
xinit_state_owner() {
  local top="${XINIT_CFG[STATE_DIR]-}" owner uid gid
  [ "$(id -u)" = 0 ] || return 1
  [ -d "$top" ] || return 1
  owner="$(stat -c '%u:%g' -- "$top" 2>/dev/null)" || return 1
  uid="${owner%%:*}"
  gid="${owner#*:}"
  [[ "$uid" =~ ^[0-9]+$ && "$gid" =~ ^[0-9]+$ ]] || return 1
  [ "$uid" != 0 ] || return 1
  XINIT_STATE_OWNER_UID="$uid"
  XINIT_STATE_OWNER_GID="$gid"
}

# xinit_state_run_as_owner <input file> <xinit argument>...: run xinit as the owner of STATE_DIR,
# after xinit_state_owner. Prints what it prints, and returns its status.
xinit_state_run_as_owner() {
  local top="${XINIT_CFG[STATE_DIR]-}" input="$1" name output rc=0 environment=()
  shift
  command -v setpriv >/dev/null ||
    xinit_die "$top belongs to user $XINIT_STATE_OWNER_UID: setpriv (util-linux) is needed to write there as root"
  command -v setsid >/dev/null || xinit_die "setsid (util-linux) is needed to write in $top as root"
  # Who asked, before it reads as the owner of the directory.
  XINIT_INVOKER="$(xinit_invoker)"
  export XINIT_INVOKER
  # That user gets nothing of root's: a session of its own, so no terminal; no input but the
  # file; and of the environment only what configures xinit.
  environment=("PATH=$PATH")
  while IFS= read -r name; do
    case "$name" in XINIT_* | LANG | LC_ALL | TZ) environment+=("$name=${!name}") ;; esac
  done < <(compgen -e)
  output="$(env -i "${environment[@]}" setsid --wait setpriv --reuid="$XINIT_STATE_OWNER_UID" \
    --regid="$XINIT_STATE_OWNER_GID" --clear-groups -- "$XINIT_SELF" "$@" <"$input" \
    2> >(cat >&2))" || rc=$?
  [ -z "$output" ] || printf '%s\n' "$output"
  return "$rc"
}

# xinit_state_become_owner: root never writes in a directory that belongs to another user. When
# STATE_DIR does, run this xinit command again as that user. What it writes is then also readable
# by the periodic job.
xinit_state_become_owner() {
  local rc=0
  xinit_state_owner || return 0
  xinit_state_run_as_owner /dev/null "${XINIT_ARGV[@]}" || rc=$?
  exit "$rc"
}

# xinit_dir_is_roots <path>: a directory that root alone can write in.
xinit_dir_is_roots() {
  local info
  [ -d "$1" ] || return 1
  info="$(stat -L -c '%u %a' -- "$1" 2>/dev/null)" || return 1
  [[ "$info" =~ ^0\ [0-7]?[0-7][0145][0145]$ ]]
}

# Who decides what is at a path, as xinit_path_keeper found: XINIT_PATH_KEEPER is 0 for root,
# else the one other user who owns the directory or one above it. XINIT_PATH_OPEN is true when
# others than its owner can write in the directory, or in one above it. XINIT_PATH_LASTING is
# false when the answer may not hold tomorrow: a directory above is one where everyone creates
# what is missing, as /tmp, or one of that user in which others can write.
XINIT_PATH_KEEPER=""
XINIT_PATH_OPEN=false
XINIT_PATH_LASTING=true

# _xinit_path_owners <directory> [leaf]: look at the directory, and at each one above it unless
# "leaf" is given. Sets the two variables above. Returns 1 when two users other than root own
# them, or when nobody can tell. A sticky directory above, as /tmp, is not open: nobody
# replaces there what belongs to another.
# shellcheck disable=SC2034  # XINIT_PATH_LASTING is read by setup
_xinit_path_owners() {
  local path="${1%/}" info uid mode keeper=0 leaf=true
  local re_closed='^[0-7]?[0-7][0145][0145]$' re_sticky='^1[0-7][0-7][0-7]$'
  XINIT_PATH_KEEPER=""
  XINIT_PATH_OPEN=false
  XINIT_PATH_LASTING=true
  while :; do
    info="$(stat -L -c '%u %a' -- "${path:-/}" 2>/dev/null)" || return 1
    [[ "$info" =~ ^([0-9]+)\ ([0-7]+)$ ]] || return 1
    uid="${BASH_REMATCH[1]}"
    mode="${BASH_REMATCH[2]}"
    if [[ ! "$mode" =~ $re_closed ]]; then
      if [ "$leaf" = false ] && [[ "$mode" =~ $re_sticky ]]; then
        XINIT_PATH_LASTING=false
      else
        XINIT_PATH_OPEN=true
        [ "$leaf" = true ] || [ "$uid" = 0 ] || XINIT_PATH_LASTING=false
      fi
    fi
    if [ "$uid" != 0 ]; then
      [ "$keeper" = 0 ] || [ "$keeper" = "$uid" ] || return 1
      keeper="$uid"
    fi
    leaf=false
    # XINIT_ROOT is the root of the file system, in a test.
    [ "$path" != "${XINIT_ROOT:-}" ] && [ "${2:-}" != leaf ] || break
    path="${path%/*}"
  done
  XINIT_PATH_KEEPER="$keeper"
}

# _xinit_path_real <path>: set XINIT_PATH_REAL to the path without its links. A link leads
# where its owner wants, now and later: one is followed only when root alone can change it, that
# is when the directory that holds it is root's alone, as each one above. Returns 1 for another
# link, and for a path that does not exist.
XINIT_PATH_REAL=""
_xinit_path_real() {
  local rest="${1#/}" real="" part target links=0
  XINIT_PATH_REAL=""
  while [ -n "$rest" ]; do
    part="${rest%%/*}"
    rest="${rest#"$part"}"
    rest="${rest#/}"
    case "$part" in
      "" | .) continue ;;
      ..)
        real="${real%/*}"
        continue
        ;;
    esac
    if [ -L "$real/$part" ]; then
      links=$((links + 1))
      [ "$links" -le 40 ] || return 1
      _xinit_path_owners "${real:-/}" && [ "$XINIT_PATH_KEEPER" = 0 ] &&
        [ "$XINIT_PATH_OPEN" = false ] || return 1
      target="$(readlink -- "$real/$part" 2>/dev/null)" && [ -n "$target" ] || return 1
      [[ "$target" != /* ]] || real=""
      rest="${target#/}${rest:+/$rest}"
    else
      [ -e "$real/$part" ] || return 1
      real="$real/$part"
    fi
  done
  XINIT_PATH_REAL="${real:-/}"
}

# xinit_path_keeper <directory>: find who decides what is at this path, for root to know as
# whom it may open something there. Sets XINIT_PATH_KEEPER and XINIT_PATH_OPEN. Returns 1 when
# nobody can tell, or when more than one user other than root does.
#
# On a host, every directory above counts, by the path without its links (_xinit_path_real).
#
# In a container, only the directory itself counts: a volume is mounted with the owner and the
# mode that what runs the containers gives it, and everything in the container of XWiki is
# XWiki's anyway (docs/containers.md).
xinit_path_keeper() {
  XINIT_PATH_KEEPER=""
  XINIT_PATH_OPEN=false
  # A path with "..": what is opened later is found through a directory that is not looked at.
  [[ "$1" == /* ]] && [[ "$1/" != */../* ]] && [ -d "$1" ] || return 1
  if [ "${XINIT_LAYOUT[PROFILE]-}" = container ]; then
    _xinit_path_owners "${1%/}" leaf
    return
  fi
  _xinit_path_real "$1" && [ -d "$XINIT_PATH_REAL" ] || return 1
  _xinit_path_owners "$XINIT_PATH_REAL"
}

# xinit_path_is_roots <directory>: root alone decides what is at this path.
xinit_path_is_roots() {
  xinit_path_keeper "$1" && [ "$XINIT_PATH_KEEPER" = 0 ] && [ "$XINIT_PATH_OPEN" = false ]
}

# The most that is read from a log file at once, and for how long: a log is not always one.
XINIT_LOGFILE_MAX=16777216
XINIT_LOGFILE_PATIENCE=30

# xinit_logfile_tail <file> <tail argument>...: print the end of a log file, as tail does with
# these arguments. Returns 1 when the file cannot be read.
#
# The directory of a log often belongs to the user XWiki runs as, and root opens nothing where
# another user decides: it reads the file as that user (xinit_path_keeper), who gets no terminal
# and nothing of the environment of root, and never the group of root. Where more than one user
# decides, or others can write in a directory of root, root reads nothing at all. The file has to be a file, not a link to one. The reading
# has an end: the last XINIT_LOGFILE_MAX bytes, XINIT_LOGFILE_PATIENCE seconds.
xinit_logfile_tail() {
  local file="$1" dir owner uid gid="" rc=0 limit=()
  shift
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  ! command -v timeout >/dev/null 2>&1 || limit=(timeout "$XINIT_LOGFILE_PATIENCE")
  dir="${file%/*}"
  dir="${dir:-/}"
  if [ "$(id -u)" = 0 ]; then
    xinit_path_keeper "$dir" || return 1
    uid="$XINIT_PATH_KEEPER"
    # A directory of root that others can write in, or under one: root reads nothing there.
    [ "$uid" != 0 ] || [ "$XINIT_PATH_OPEN" = false ] || return 1
  fi
  if [ "${uid:-0}" != 0 ]; then
    # The group of the directory, when that user gave it: else the group of that user.
    owner="$(stat -L -c '%u:%g' -- "$dir" 2>/dev/null)" || return 1
    if [ "${owner%%:*}" = "$uid" ] && [[ "${owner#*:}" =~ ^[1-9][0-9]*$ ]]; then
      gid="${owner#*:}"
    else
      gid="$(id -g -- "$uid" 2>/dev/null)" && [[ "$gid" =~ ^[1-9][0-9]*$ ]] || return 1
    fi
    command -v setpriv >/dev/null 2>&1 && command -v setsid >/dev/null 2>&1 || return 1
    env -i "PATH=$PATH" setsid --wait setpriv --reuid="$uid" --regid="$gid" --clear-groups -- \
      "${limit[@]}" tail "$@" -- "$file" </dev/null 2>/dev/null |
      tail -c "$XINIT_LOGFILE_MAX" || rc="${PIPESTATUS[0]}"
  else
    [ -r "$file" ] || return 1
    "${limit[@]}" tail "$@" -- "$file" </dev/null 2>/dev/null |
      tail -c "$XINIT_LOGFILE_MAX" || rc="${PIPESTATUS[0]}"
  fi
  return "$rc"
}

# xinit_invoker: print the name of the user who runs this command, through sudo or not.
xinit_invoker() {
  local name="${XINIT_INVOKER:-${SUDO_USER:-}}"
  [ -n "$name" ] || name="$(id -un 2>/dev/null)" || name="unknown"
  printf '%s\n' "$name"
}

# xinit_state_write <file> <KEY=value>...: replace a state file. Returns 1 when that fails.
xinit_state_write() {
  local file="$1" tmp
  shift
  xinit_dir_ensure "${file%/*}" || return 1
  # mktemp creates the file for its owner only.
  tmp="$(mktemp -- "$file.XXXXXX" 2>/dev/null)" || return 1
  if printf '%s\n' "$@" >"$tmp" && mv -f -- "$tmp" "$file"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

# xinit_state_read <file> <associative array name>: read a state file into the array. Returns 1
# when there is no such file, 2 when it cannot be read or when this user cannot tell.
xinit_state_read() {
  local file="$1" line dir
  local -n _state="$2"
  local re='^([A-Z][A-Z0-9_]*)=(.*)$'
  _state=()
  if [ ! -e "$file" ]; then
    # Missing, or out of sight: in a directory this user may not look into.
    dir="${file%/*}"
    while [ -n "$dir" ] && [ ! -e "$dir" ]; do
      dir="${dir%/*}"
    done
    [ -z "$dir" ] || [ -x "$dir" ] || return 2
    return 1
  fi
  [ -f "$file" ] && [ -r "$file" ] || return 2
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ $re ]] || continue
    # No control character: a value may end up on a terminal.
    _state[${BASH_REMATCH[1]}]="${BASH_REMATCH[2]//[[:cntrl:]]/ }"
  done <"$file"
}

# xinit_state_text <text> <max length>: print a text as a state file can hold it: on one line,
# without control characters, and cut to the length.
xinit_state_text() {
  local text="${1//[[:cntrl:]]/ }"
  printf '%s\n' "${text:0:$2}"
}

# xinit_lock_acquire: take the lock of this instance, until this process ends. Returns 1 when
# another process holds it. Does not wait.
xinit_lock_acquire() {
  local dir old_umask owner
  dir="$(xinit_run_dir)"
  xinit_dir_ensure "$dir" || xinit_die "cannot create $dir"
  # Nothing is opened in a directory of another user: root least of all.
  owner="$(stat -c '%u' -- "$dir" 2>/dev/null)" || owner=""
  [ "$owner" = "$(id -u)" ] ||
    xinit_die "$dir belongs to another user: use 'systemctl start xinit-watch@$XINIT_INSTANCE.service'"
  old_umask="$(umask)"
  umask 077
  if ! { exec {XINIT_LOCK_FD}>>"$dir/lock"; } 2>/dev/null; then
    XINIT_LOCK_FD=""
    xinit_die "cannot open the lock $dir/lock"
  fi
  umask "$old_umask"
  flock -n "$XINIT_LOCK_FD"
}
