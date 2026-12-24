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
# `xinit setup`: install what makes xinit run by itself on a host with systemd. Sourced, never
# executed.
#
# For one instance, it writes:
#   - a sysusers.d file, for the user the periodic job runs as;
#   - a drop-in of the unit that runs XWiki: restart on failure, and a notification on a crash;
#   - xinit-watch@<instance>.service and .timer: the periodic job;
#   - xinit-act@<instance>.path and .service: how the periodic job, which is not root, gets
#     XWiki restarted or a thread dump taken;
#   - xinit-notify@<instance>.service: the notification of a crash;
#   - xinit-warmup@<instance>.service: the first requests after each start of XWiki, which the
#     drop-in starts;
#   - the credentials file of the db check, from XWiki's own configuration;
#   - with PROM_TEXTFILE_DIR, a link there to the metrics, which the job writes in a directory of
#     its own;
#   - when LOG_SOURCE names a log file, a file that makes logrotate rotate it;
#   - a manifest of all this, which `xinit setup --undo` removes.

# JVM options to add to the unit that runs XWiki, as -Xmx2g or a Java agent.
xinit_config_define JVM_OPTS_APPEND ""
# How many rotated logs logrotate keeps, one a day, of the log file that LOG_SOURCE names.
# 0: xinit gives logrotate nothing to rotate.
xinit_config_define LOG_ROTATE_KEEP 14

# The user the periodic job runs as.
XINIT_SERVICE_USER=xinit
# What _xinit_setup_groups and _xinit_setup_jvm_options found.
XINIT_SETUP_GROUPS=""
XINIT_SETUP_JVM=""

# The plan: the files to write, in order.
declare -ga XINIT_SETUP_PATH=() XINIT_SETUP_CONTENT=() XINIT_SETUP_MODE=() XINIT_SETUP_OWNER=()
declare -ga XINIT_SETUP_SECRET=() XINIT_SETUP_CHANGE=()
# The units to enable, the commands to run, and what the administrator has to know.
declare -ga XINIT_SETUP_ENABLE=() XINIT_SETUP_COMMANDS=() XINIT_SETUP_WARNINGS=()
# The links: where each is, what it leads to, and what becomes of it (create, update, unchanged,
# remove).
declare -ga XINIT_SETUP_LINK=() XINIT_SETUP_LINK_TARGET=() XINIT_SETUP_LINK_CHANGE=()
# Where the periodic job writes its metrics: a directory of its own, which systemd creates
# (CacheDirectory=). It is not root, and cannot write where the collector reads.
XINIT_SETUP_CACHE_DIR=/var/cache/xinit
# true: the job has to run once before the link to its metrics is made.
XINIT_SETUP_FIRST_RUN=false
# What _xinit_setup_user_may found: true when everyone may.
XINIT_SETUP_FOR_ALL=false

# _xinit_setup_file <path> <mode> <owner, or empty for root> <secret: 0|1> <content>: add a file
# to the plan.
_xinit_setup_file() {
  XINIT_SETUP_PATH+=("$1")
  XINIT_SETUP_MODE+=("$2")
  XINIT_SETUP_OWNER+=("$3")
  XINIT_SETUP_SECRET+=("$4")
  XINIT_SETUP_CONTENT+=("$5")
}

# _xinit_setup_manifest: print the path of the manifest of this instance. It is kept with the
# configuration, which only root writes: --undo removes what it lists.
_xinit_setup_manifest() {
  printf '%s/setup/%s.manifest\n' "${XINIT_CONF_DIR:-/etc/xinit}" "$XINIT_INSTANCE"
}

# _xinit_setup_groups: set XINIT_SETUP_GROUPS to the groups the periodic job needs to read what
# root reads: the journal, and the files of the installation that are not readable by everyone.
# Not called as $(...): its warnings would be lost.
_xinit_setup_groups() {
  local root="${XINIT_ROOT:-}" file path info mode group other mine want
  local groups=" systemd-journal "
  local files=("$root${XINIT_LAYOUT[CONFIG_DIR]-}/hibernate.cfg.xml"
    "$root${XINIT_LAYOUT[CONFIG_DIR]-}/xwiki.properties"
    "$root${XINIT_LAYOUT[WEBAPP_DIR]-}/META-INF/extension.xed")
  local hook="xinit_profile_${XINIT_LAYOUT[PROFILE]//-/_}_files" log=""
  # The log file that the oom check reads.
  if [[ "${XINIT_LAYOUT[LOG_SOURCE]-}" == file:/* ]]; then
    log="$root${XINIT_LAYOUT[LOG_SOURCE]#file:}"
    files+=("$log")
  fi
  if declare -F "$hook" >/dev/null; then
    while IFS= read -r file; do
      [ -n "$file" ] && files+=("$file")
    done < <("$hook")
  fi
  if [ -n "$log" ] && path="$(_xinit_setup_hidden "$log")"; then
    XINIT_SETUP_WARNINGS+=("the periodic job cannot see the log file ${log#"$root"}: its unit sees nothing of $path. The oom check cannot tell there: keep the log elsewhere, or take oom out of CHECKS and ACT_ON")
  fi
  for file in "${files[@]}"; do
    [ -e "$file" ] || continue
    # The file, then each directory above it, up to the root of the installation.
    path="$file"
    while [ -n "$path" ] && [ "$path" != "$root" ] && [ "$path" != / ]; do
      info="$(stat -L -c '%A %G' -- "$path" 2>/dev/null)" || break
      mode="${info%% *}"
      group="${info#* }"
      # -rw-r--r-- or drwxr-xr-x: a file has to be read, a directory entered. The 8th or 10th
      # character says whether everyone may, the 5th or 7th whether its group may.
      if [ -d "$path" ]; then other="${mode:9:1}" && mine="${mode:6:1}" && want=x; else other="${mode:7:1}" && mine="${mode:4:1}" && want=r; fi
      if [ "$other" != "$want" ] && [ "$other" != t ]; then
        case "$group" in
          root | shadow | disk | sudo | wheel | adm | staff | kmem | docker | lxd) mine="" ;;
        esac
        if [ "$mine" = "$want" ] && [[ "$group" =~ ^[A-Za-z_][A-Za-z0-9_.-]*$ ]]; then
          [[ "$groups" == *" $group "* ]] || groups+="$group "
        else
          if [ "$file" = "$log" ]; then
            XINIT_SETUP_WARNINGS+=("the user $XINIT_SERVICE_USER cannot read the log file ${file#"$root"}: the oom check of the periodic job cannot tell, and the job says that XWiki is not watched. Let a group of its own read the file and enter its directory (not $group), or take oom out of CHECKS and ACT_ON")
          else
            XINIT_SETUP_WARNINGS+=("the user $XINIT_SERVICE_USER cannot read ${file#"$root"}: set in the configuration what xinit reads from it")
          fi
          break
        fi
      fi
      path="${path%/*}"
    done
  done
  groups="${groups# }"
  XINIT_SETUP_GROUPS="${groups% }"
}

# _xinit_setup_sandbox: print the options that confine a unit of xinit.
_xinit_setup_sandbox() {
  printf '%s\n' "ProtectSystem=strict" "PrivateTmp=yes" "PrivateDevices=yes" \
    "NoNewPrivileges=yes" "ProtectKernelTunables=yes" "ProtectKernelModules=yes" \
    "ProtectControlGroups=yes" "RestrictSUIDSGID=yes" "LockPersonality=yes"
  # Unless xinit itself is installed there.
  case "$XINIT_SELF" in
    /home/* | /root/* | /run/user/*) ;;
    *) printf '%s\n' "ProtectHome=yes" ;;
  esac
}

# _xinit_setup_check_self: warn when someone else than root can change the xinit that the units
# will run, some of them as root.
_xinit_setup_check_self() {
  local path info
  for path in "$XINIT_SELF" "$XINIT_LIB_DIR"; do
    while [ -n "$path" ]; do
      info="$(stat -c '%u %a' -- "$path" 2>/dev/null)" || info=""
      # Owned by root, and writable neither by its group nor by the others. A sticky directory,
      # as /tmp, is fine: nobody can replace there what belongs to root.
      if [[ ! "$info" =~ ^0\ (1[0-7]{3}|[0-7]?[0-7][0145][0145])$ ]]; then
        XINIT_SETUP_WARNINGS+=("xinit is installed where another user than root can change it ($path): the units run it, some as root. Install it in a directory of root")
        return 0
      fi
      path="${path%/*}"
    done
  done
}

# _xinit_setup_credentials: add the credentials file of the db check to the plan, when the
# password can be read from XWiki's configuration and the file is not the administrator's own.
_xinit_setup_credentials() {
  local type="${XINIT_LAYOUT[DB_TYPE]-}" file hibernate password content
  local bs='\\' colon='\:' dq='\"'
  # A file the administrator names with DB_CREDENTIALS is the administrator's to write.
  [ -z "${XINIT_CFG[DB_CREDENTIALS]-}" ] || return 0
  file="${XINIT_CONF_DIR:-/etc/xinit}/credentials/$XINIT_INSTANCE"
  case "$type" in
    postgresql) file+=".pgpass" ;;
    mysql | mariadb) file+=".my.cnf" ;;
    *) return 0 ;;
  esac
  if [ -e "$file" ] && ! _xinit_setup_listed "$file"; then
    # Not written by an earlier setup: it stays as it is.
    return 0
  fi
  hibernate="${XINIT_ROOT:-}${XINIT_LAYOUT[CONFIG_DIR]-}/hibernate.cfg.xml"
  password="$(xinit_hibernate_get "$hibernate" connection.password 2>/dev/null)" || password=""
  if [ -z "$password" ] || [[ "$password" == *[[:cntrl:]]* ]]; then
    XINIT_SETUP_WARNINGS+=("no database password could be read from ${hibernate#"${XINIT_ROOT:-}"}: the db check will only test the port")
    return 0
  fi
  # Quoted replacements: bash 5.2 otherwise reads & in a replacement as "the matched text".
  case "$type" in
    postgresql)
      password="${password//\\/"$bs"}"
      password="${password//:/"$colon"}"
      content="*:*:*:*:$password"
      ;;
    *)
      password="${password//\\/"$bs"}"
      password="${password//\"/"$dq"}"
      content="[client]"$'\n'"password=\"$password\""
      ;;
  esac
  _xinit_setup_file "$file" 0600 "$XINIT_SERVICE_USER" 1 "$content"
}

# _xinit_setup_listed <path>: the manifest of this instance lists this file.
_xinit_setup_listed() {
  local manifest kind path
  manifest="$(_xinit_setup_manifest)"
  [ -f "$manifest" ] || return 1
  while read -r kind path; do
    [ "$kind" = file ] && [ "$path" = "$1" ] && return 0
  done <"$manifest"
  return 1
}

# _xinit_setup_jvm_options: set XINIT_SETUP_JVM to the Environment= line that adds
# JVM_OPTS_APPEND, or to nothing. The java launcher reads JDK_JAVA_OPTIONS itself, whatever
# starts it. Not called as $(...): its warnings and its errors would be lost.
_xinit_setup_jvm_options() {
  local options="${XINIT_CFG[JVM_OPTS_APPEND]-}" pid="${XINIT_LAYOUT[JVM_PID]-}" cmdline=""
  local percent='%%'
  XINIT_SETUP_JVM=""
  [ -n "$options" ] || return 0
  if [[ "$options" == *[\"\\[:cntrl:]]* ]]; then
    xinit_die "JVM_OPTS_APPEND cannot hold a double quote, a backslash or a control character"
  fi
  # An option on the command line wins over the same one in JDK_JAVA_OPTIONS.
  if [ -n "$pid" ] && [ -r "${XINIT_ROOT:-}/proc/$pid/cmdline" ]; then
    cmdline="$(tr '\0' ' ' <"${XINIT_ROOT:-}/proc/$pid/cmdline")"
  fi
  if [[ " $options" == *" -Xmx"* && " $cmdline" == *" -Xmx"* ]]; then
    XINIT_SETUP_WARNINGS+=("-Xmx is already on the command line of the JVM, where it wins over JVM_OPTS_APPEND: change it where it is set")
  fi
  XINIT_SETUP_JVM="Environment=\"JDK_JAVA_OPTIONS=${options//%/"$percent"}\""
}

# _xinit_setup_logrotate: add to the plan the file that makes logrotate rotate the log file of
# XWiki, when LOG_SOURCE names one: a JVM whose output goes to a file, as catalina.out, fills
# the disk in the end. Nothing is planned, and a warning says why, when the file cannot be
# rotated safely, or when logrotate rotates it already.
_xinit_setup_logrotate() {
  local root="${XINIT_ROOT:-}" source="${XINIT_LAYOUT[LOG_SOURCE]-}" keep file dir names line
  local conf target out su="" seen=false duplicate=false ours=false uid user group
  # A logrotate file reads a space, a quote and a wildcard in its own way.
  local re_path='^(/[A-Za-z0-9_+.-]+)+$' re_names='^[a-z_][a-z0-9_-]* [a-z_][a-z0-9_-]*$'
  keep="$(xinit_config_number LOG_ROTATE_KEEP)" ||
    xinit_die "LOG_ROTATE_KEEP has to be a number: ${XINIT_CFG[LOG_ROTATE_KEEP]-}"
  [[ "$source" == file:/* ]] && [ "$keep" -gt 0 ] || return 0
  file="${source#file:}"
  conf="$root/etc/logrotate.d"
  target="$conf/xinit-$XINIT_INSTANCE.conf"
  if [[ ! "$file" =~ $re_path ]] || [[ "$file/" == */../* ]] || [[ "$file/" == */./* ]]; then
    XINIT_SETUP_WARNINGS+=("the log file of LOG_SOURCE is not rotated: a logrotate file takes a path of letters, digits and _ + . - only")
    return 0
  fi
  if ! command -v logrotate >/dev/null 2>&1 || [ ! -d "$conf" ]; then
    XINIT_SETUP_WARNINGS+=("nothing rotates $file: logrotate is not installed")
    return 0
  fi
  if ! xinit_path_is_roots "$conf"; then
    XINIT_SETUP_WARNINGS+=("nothing rotates $file: ${conf#"$root"} is not a directory that root alone can write in")
    return 0
  fi
  dir="${file%/*}"
  dir="$root${dir:-/}"
  if [ ! -d "$dir" ]; then
    XINIT_SETUP_WARNINGS+=("nothing rotates $file: its directory does not exist")
    return 0
  fi
  # logrotate works there every day: who decides today has to decide tomorrow too.
  if ! xinit_path_keeper "$dir" || [ "$XINIT_PATH_LASTING" = false ] ||
    { [ "$XINIT_PATH_KEEPER" = 0 ] && [ "$XINIT_PATH_OPEN" = true ]; }; then
    XINIT_SETUP_WARNINGS+=("nothing rotates $file: more than one user can change its directory or one above it, or a link in its path is not root's alone. Name the file by its real path")
    return 0
  fi
  # Where another user decides, logrotate works as that user: root writes nothing there. That
  # user has to own the directory of the log, to write in it.
  if [ "$XINIT_PATH_KEEPER" != 0 ]; then
    # Asked at once: the names are those of the directory that this user owns.
    names="$(stat -L -c '%u %U %G' -- "$dir" 2>/dev/null)" || names=""
    uid="${names%% *}"
    names="${names#* }"
    user="${names%% *}"
    group="${names#* }"
    # Never with the group of root: with the group of that user.
    if [ "$group" = root ]; then
      group="$(id -gn -- "$user" 2>/dev/null)" || group=""
    fi
    if [ "$uid" != "$XINIT_PATH_KEEPER" ] || [[ ! "$user $group" =~ $re_names ]] ||
      [ "$user" = root ] || [ "$group" = root ]; then
      XINIT_SETUP_WARNINGS+=("nothing rotates $file: a directory above its own belongs to another user, or its directory has no owner that logrotate could work as")
      return 0
    fi
    su="
    su $user $group"
  fi
  # What logrotate does already, in its own words: its debug mode reads its configuration and
  # changes nothing. A file that two entries name is an error for it, every day. The entry of
  # an earlier setup is not another one, when it is for this file.
  if [ -f "$target" ] && grep -qxF -- "$file {" "$target" 2>/dev/null; then
    ours=true
  fi
  out="$(logrotate -d -- "$root/etc/logrotate.conf" 2>&1)" || true
  while IFS= read -r line; do
    case "$line" in
      "considering log $file") seen=true ;;
      *"duplicate log entry for $file") duplicate=true ;;
    esac
  done < <(printf '%s\n' "$out")
  if [ "$duplicate" = true ] || { [ "$seen" = true ] && [ "$ours" = false ]; }; then
    XINIT_SETUP_WARNINGS+=("logrotate already rotates $file: xinit adds nothing")
    return 0
  fi
  _xinit_setup_file "$target" 0644 "" 0 \
    "# Written by 'xinit setup' for the instance $XINIT_INSTANCE. Removed by 'xinit setup --undo'.
# The log file of XWiki, which its JVM keeps open: it is copied, then emptied. What the JVM
# writes between the two is lost.
$file {$su
    daily
    rotate $keep
    copytruncate
    compress
    delaycompress
    missingok
    notifempty
}"
}

# _xinit_setup_root_dir <path>: a directory that root alone can write in: the only kind where
# root makes or removes a link.
_xinit_setup_root_dir() { xinit_dir_is_roots "$1"; }

# _xinit_setup_metrics_target: print the file the job writes its metrics in.
_xinit_setup_metrics_target() {
  printf '%s/xinit-%s.prom\n' "$XINIT_SETUP_CACHE_DIR" "$XINIT_INSTANCE"
}

# _xinit_setup_metrics_link: with PROM_TEXTFILE_DIR, add to the plan the link that gives the
# collector the metrics of the job. Root makes it in a directory of its own only: for another
# one, a warning says how.
_xinit_setup_metrics_link() {
  local dir="${XINIT_METRICS[DIR]-}" target link current change
  [ -n "$dir" ] && [ "$dir" != "$XINIT_SETUP_CACHE_DIR" ] || return 0
  target="$(_xinit_setup_metrics_target)"
  link="$dir/xinit-$XINIT_INSTANCE.prom"
  # A path with .. is not one that --undo would take from the manifest.
  if [[ "$dir" == *..* ]] || ! _xinit_setup_root_dir "$dir"; then
    XINIT_SETUP_WARNINGS+=("PROM_TEXTFILE_DIR is not a directory that root alone can write in, named without '..': no link is made there. The periodic job writes its metrics in $target: give them to the collector with: ln -s $target $(printf '%q' "$link")")
    return 0
  fi
  if [ -L "$link" ]; then
    current="$(readlink -- "$link" 2>/dev/null)" || current=""
    if [ "$current" = "$target" ]; then change=unchanged; else change=update; fi
  elif [ -f "$link" ]; then
    # What xinit watch wrote there when root ran it, before this setup: the link takes its place.
    change=update
  elif [ -e "$link" ]; then
    XINIT_SETUP_WARNINGS+=("$link is not a file: it is left as it is. The periodic job writes its metrics in $target")
    return 0
  else
    change=create
  fi
  XINIT_SETUP_LINK+=("$link")
  XINIT_SETUP_LINK_TARGET+=("$target")
  XINIT_SETUP_LINK_CHANGE+=("$change")
  # A link to nothing is an error for the collector: the job runs once first.
  if [ "$change" != unchanged ] && [ ! -e "${XINIT_ROOT:-}$target" ]; then
    XINIT_SETUP_FIRST_RUN=true
  fi
}

# _xinit_setup_old_link <path>: add to the plan, to be removed, a link that the manifest lists.
# Only a link that setup made is: by its name, to the metrics of this instance. A manifest is
# never a way to remove something else. Root removes nothing in a directory that is not its own.
_xinit_setup_old_link() {
  local path="$1" target
  target="$(_xinit_setup_metrics_target)"
  case "$path" in
    *..*) return 0 ;;
    /*"/xinit-$XINIT_INSTANCE.prom") ;;
    *) return 0 ;;
  esac
  if ! _xinit_setup_root_dir "${path%/*}"; then
    [ ! -d "${path%/*}" ] ||
      XINIT_SETUP_WARNINGS+=("${path%/*} is no longer a directory that root alone can write in: the link to the metrics is left there. Remove it with: rm $(printf '%q' "$path")")
    return 0
  fi
  [ -L "$path" ] && [ "$(readlink -- "$path" 2>/dev/null)" = "$target" ] || return 0
  XINIT_SETUP_LINK+=("$path")
  XINIT_SETUP_LINK_TARGET+=("$target")
  XINIT_SETUP_LINK_CHANGE+=(remove)
}

# _xinit_setup_user_may <r|x> <path>: the user of the periodic job may read this file, or enter
# this directory, going by its owner, its group and its mode. Sets XINIT_SETUP_FOR_ALL to true
# when everyone may. A path that cannot be looked at is taken as fine: there is nothing to tell.
_xinit_setup_user_may() {
  local bit=4 info owner group mode user="$XINIT_SERVICE_USER"
  XINIT_SETUP_FOR_ALL=false
  [ "$1" = r ] || bit=1
  info="$(stat -L -c '%U %G %a' -- "$2" 2>/dev/null)" || return 0
  read -r owner group mode < <(printf '%s\n' "$info") || return 0
  [[ "$mode" =~ ^[0-7]{3,4}$ ]] || return 0
  mode=$((8#$mode))
  [ $((mode & bit)) -eq 0 ] || XINIT_SETUP_FOR_ALL=true
  if [ "$owner" = "$user" ]; then
    [ $(((mode >> 6) & bit)) -ne 0 ]
  elif [[ " $user $XINIT_SETUP_GROUPS " == *" $group "* ]]; then
    [ $(((mode >> 3) & bit)) -ne 0 ]
  else
    [ $((mode & bit)) -ne 0 ]
  fi
}

# _xinit_setup_hidden <path>: print the directory that hides this path from the periodic job,
# whatever its owner and its mode: its unit has its own /tmp, and no home directory.
_xinit_setup_hidden() {
  local path="$1" root="${XINIT_ROOT:-}"
  [ -z "$root" ] || path="${path#"$root"}"
  case "$path" in
    /tmp/* | /var/tmp/*) printf '%s\n' "${path%/"${path#/*tmp/}"}" ;;
    /home/* | /root/* | /run/user/*)
      # Unless xinit itself is installed there: see _xinit_setup_sandbox.
      case "$XINIT_SELF" in
        /home/* | /root/* | /run/user/*) return 1 ;;
      esac
      path="${path#/}"
      case "$path" in run/*) printf '/run/user\n' ;; *) printf '/%s\n' "${path%%/*}" ;; esac
      ;;
    *) return 1 ;;
  esac
}

# _xinit_setup_secret_file <path>: warn when the periodic job cannot read a credentials file of
# the notifications, or when everyone can. The file is the administrator's: setup changes
# nothing of it.
_xinit_setup_secret_file() {
  local file="$1" dir stop="" hidden user="$XINIT_SERVICE_USER" n prepared closed=false
  local conf="${XINIT_CONF_DIR:-/etc/xinit}" quoted
  [[ "$file" == /* ]] && [ -f "$file" ] || return 0
  quoted="$(printf '%q' "$file")"
  # The directories above it, up to the one of the configuration, which the job reads anyway.
  case "$file" in
    "$conf"/*) stop="$conf" ;;
    *)
      if hidden="$(_xinit_setup_hidden "$file")"; then
        XINIT_SETUP_WARNINGS+=("the periodic job does not see $file: its unit has no access to $hidden. Put the file elsewhere, as in $conf/credentials")
        return 0
      fi
      [ -z "${XINIT_ROOT:-}" ] || [[ "$file" != "$XINIT_ROOT"/* ]] || stop="$XINIT_ROOT"
      ;;
  esac
  dir="${file%/*}"
  while [ -n "$dir" ] && [ "$dir" != "$stop" ]; do
    # Setup itself opens to the job, and to nobody else, the directory it writes a credentials
    # file in.
    prepared=false
    for n in "${!XINIT_SETUP_PATH[@]}"; do
      [ -z "${XINIT_SETUP_OWNER[$n]}" ] || [ "${XINIT_SETUP_PATH[$n]%/*}" != "$dir" ] || prepared=true
    done
    if [ "$prepared" = true ]; then
      closed=true
    elif ! _xinit_setup_user_may x "$dir"; then
      XINIT_SETUP_WARNINGS+=("the user $user cannot read $file, which the periodic job needs: it cannot enter $dir. Let its group in: chgrp $user $(printf '%q' "$dir") && chmod g+x $(printf '%q' "$dir")")
      return 0
    elif [ "$XINIT_SETUP_FOR_ALL" = false ]; then
      closed=true
    fi
    dir="${dir%/*}"
  done
  if ! _xinit_setup_user_may r "$file"; then
    XINIT_SETUP_WARNINGS+=("the user $user cannot read $file, which the periodic job needs. Give it to that user: chown $user $quoted")
  elif [ "$XINIT_SETUP_FOR_ALL" = true ] && [ "$closed" = false ]; then
    XINIT_SETUP_WARNINGS+=("everyone can read $file, which holds a secret. Close it: chmod o= $quoted")
  fi
}

# _xinit_setup_notify_files: look at the credentials files of the notifications: the login to
# the mail server and the webhook.
_xinit_setup_notify_files() {
  local conf="${XINIT_CONF_DIR:-/etc/xinit}"
  _xinit_setup_secret_file "${XINIT_CFG[MAIL_SMTP_NETRC]:-$conf/credentials/smtp.netrc}"
  _xinit_setup_secret_file "${XINIT_CFG[WEBHOOK_CREDENTIALS]:-$conf/credentials/webhook}"
}

# _xinit_setup_plan: fill the plan for this instance.
_xinit_setup_plan() {
  local root="${XINIT_ROOT:-}" i="$XINIT_INSTANCE" unit="${XINIT_LAYOUT[UNIT]}"
  local systemd="$root/etc/systemd/system" self="$XINIT_SELF" user="$XINIT_SERVICE_USER"
  local state run state_name run_name groups sandbox jvm warmup_timeout metrics="" cache=""
  local http_timeout db_timeout notify_timeout
  local header="# Written by 'xinit setup' for the instance $i. Removed by 'xinit setup --undo'."
  state="$(_xinit_instance_dir STATE_DIR)"
  run="$(_xinit_instance_dir RUN_DIR)"
  state="${state%/*}"
  run="${run%/*}"
  # systemd creates them, for the user of the periodic job.
  [[ "$state" =~ ^/var/lib/[A-Za-z0-9_.-]+$ ]] ||
    xinit_die "setup: STATE_DIR has to be a directory of /var/lib: $state"
  [[ "$run" =~ ^/run/[A-Za-z0-9_.-]+$ ]] ||
    xinit_die "setup: RUN_DIR has to be a directory of /run: $run"
  [[ "$self" != *[[:space:]%\"\\\']* ]] ||
    xinit_die "setup: xinit cannot be run by systemd from $self: install it in a path without spaces or quotes"
  state_name="${state#/var/lib/}"
  run_name="${run#/run/}"
  _xinit_setup_groups
  groups="$XINIT_SETUP_GROUPS"
  sandbox="$(_xinit_setup_sandbox)"
  _xinit_setup_jvm_options
  jvm="$XINIT_SETUP_JVM"
  warmup_timeout="$(xinit_duration_seconds "${XINIT_CFG[WARMUP_TIMEOUT]-}")" ||
    xinit_die "WARMUP_TIMEOUT is not a duration: ${XINIT_CFG[WARMUP_TIMEOUT]-}"
  # The unit that notifies a crash runs the checks, builds a report, then sends: the longest
  # waits of the checks and of the report, and three minutes for the rest. Five minutes at least.
  http_timeout="$(xinit_config_number HTTP_TIMEOUT decimal)" || http_timeout=30
  db_timeout="$(xinit_config_number DB_TIMEOUT)" || db_timeout=10
  http_timeout="${http_timeout%%.*}"
  [ "$http_timeout" -le 3600 ] || http_timeout=3600
  [ "$db_timeout" -le 3600 ] || db_timeout=3600
  notify_timeout=$((2 * http_timeout + 3 * db_timeout + 180))
  [ "$notify_timeout" -ge 300 ] || notify_timeout=300
  xinit_metrics_config || xinit_die "${XINIT_METRICS[ERROR]}"
  if [ -n "${XINIT_METRICS[DIR]}" ]; then
    metrics=" -o PROM_TEXTFILE_DIR=$XINIT_SETUP_CACHE_DIR"
    cache="
# The metrics: the job cannot write where the collector reads. It writes them here, in a
# directory of its own, and a link gives them to the collector.
CacheDirectory=${XINIT_SETUP_CACHE_DIR#/var/cache/}
CacheDirectoryMode=0755"
  fi

  _xinit_setup_file "$root/etc/sysusers.d/xinit.conf" 0644 "" 0 \
    "# Written by 'xinit setup'. Removed by 'xinit setup --undo'.
u $user - \"Xinit, the monitoring of XWiki\" $state /usr/sbin/nologin"

  _xinit_setup_file "$systemd/$unit.d/50-xinit.conf" 0644 "" 0 \
    "$header
[Service]
# A crashed XWiki is started again, and the crash is notified at once: not a stop someone asked
# for, and not one the periodic job asked for, even when XWiki had to be killed to stop.
Restart=on-failure
RestartSec=10
ExecStopPost=-+/bin/sh -c '[ \"\$\$SERVICE_RESULT\" = success ] || [ \"\$\$(systemctl show -p ActiveState --value xinit-act@$i.service)\" = activating ] || systemctl start --no-block xinit-notify@$i.service'
# The first requests are made after each start, whoever started it.
ExecStartPost=-+systemctl start --no-block xinit-warmup@$i.service${jvm:+
$jvm}"

  _xinit_setup_file "$systemd/xinit-watch@$i.service" 0644 "" 0 \
    "$header
[Unit]
Description=Xinit: check the XWiki instance $i, and restart it after repeated failures

[Service]
Type=oneshot
User=$user
Group=$user
SupplementaryGroups=$groups
ExecStart=$self -i $i$metrics watch
# What a run does is in the journal (journalctl -t xinit), and its results in the state.
StandardOutput=null
TimeoutStartSec=15min
StateDirectory=$state_name $state_name/$i
StateDirectoryMode=0700
RuntimeDirectory=$run_name/$i
RuntimeDirectoryMode=0700
RuntimeDirectoryPreserve=yes$cache
$sandbox"

  _xinit_setup_file "$systemd/xinit-watch@$i.timer" 0644 "" 0 \
    "$header
[Unit]
Description=Xinit: check the XWiki instance $i every minute

[Timer]
OnBootSec=2min
OnUnitActiveSec=1min
AccuracySec=5s

[Install]
WantedBy=timers.target"

  _xinit_setup_file "$systemd/xinit-act@$i.path" 0644 "" 0 \
    "$header
[Unit]
Description=Xinit: requests of the periodic job of the XWiki instance $i

[Path]
PathExists=$run/$i/request-thread-dump
PathExists=$run/$i/request-restart

[Install]
WantedBy=multi-user.target"

  _xinit_setup_file "$systemd/xinit-act@$i.service" 0644 "" 0 \
    "$header
[Unit]
Description=Xinit: restart the XWiki instance $i, or take a thread dump of it

[Service]
Type=oneshot
ExecStart=$self -i $i act
TimeoutStartSec=10min
ReadWritePaths=-$run
$sandbox"

  _xinit_setup_file "$systemd/xinit-notify@$i.service" 0644 "" 0 \
    "$header
[Unit]
Description=Xinit: notify that the XWiki instance $i has crashed

[Service]
Type=oneshot
User=$user
Group=$user
SupplementaryGroups=$groups
ExecStart=$self -i $i notify crash
# The checks and the report of the crash take time, and a server that does not answer more:
# longer than their longest waits, so that the notification is not cut short.
TimeoutStartSec=$notify_timeout
# It remembers what it notified, not to say it again and again, and stores its report.
StateDirectory=$state_name $state_name/$i
StateDirectoryMode=0700
$sandbox"

  _xinit_setup_file "$systemd/xinit-warmup@$i.service" 0644 "" 0 \
    "$header
[Unit]
Description=Xinit: first requests to the XWiki instance $i after its start
After=$unit
PartOf=$unit

[Service]
Type=oneshot
User=$user
Group=$user
SupplementaryGroups=$groups
ExecStart=$self -i $i warmup
TimeoutStartSec=$((warmup_timeout + 60))
$sandbox"

  _xinit_setup_credentials
  _xinit_setup_logrotate
  _xinit_setup_notify_files
  _xinit_setup_metrics_link
  _xinit_setup_check_self
  XINIT_SETUP_ENABLE=("xinit-act@$i.path" "xinit-watch@$i.timer")
}

# _xinit_setup_compare: set XINIT_SETUP_CHANGE for each file of the plan: create, update or
# unchanged.
_xinit_setup_compare() {
  local n path
  for n in "${!XINIT_SETUP_PATH[@]}"; do
    path="${XINIT_SETUP_PATH[$n]}"
    if [ ! -e "$path" ]; then
      XINIT_SETUP_CHANGE[n]=create
    elif printf '%s\n' "${XINIT_SETUP_CONTENT[$n]}" | cmp -s - "$path"; then
      XINIT_SETUP_CHANGE[n]=unchanged
    else
      XINIT_SETUP_CHANGE[n]=update
    fi
  done
}

# _xinit_setup_print <format> <action> <dry run: true|false>: print the plan.
_xinit_setup_print() {
  local format="$1" action="$2" dry="$3" n sep="" item path
  if [ "$format" = json ]; then
    printf '{"instance":%s,"action":"%s","dry_run":%s,"files":[' \
      "$(xinit_json_string "$XINIT_INSTANCE")" "$action" "$dry"
    for n in "${!XINIT_SETUP_PATH[@]}"; do
      printf '%s{"path":%s,"change":"%s"}' "$sep" \
        "$(xinit_json_string "${XINIT_SETUP_PATH[$n]#"${XINIT_ROOT:-}"}")" "${XINIT_SETUP_CHANGE[$n]}"
      sep=","
    done
    printf '],"links":['
    sep=""
    for n in "${!XINIT_SETUP_LINK[@]}"; do
      printf '%s{"path":%s,"target":%s,"change":"%s"}' "$sep" \
        "$(xinit_json_string "${XINIT_SETUP_LINK[$n]}")" \
        "$(xinit_json_string "${XINIT_SETUP_LINK_TARGET[$n]}")" "${XINIT_SETUP_LINK_CHANGE[$n]}"
      sep=","
    done
    printf '],"commands":['
    sep=""
    for item in "${XINIT_SETUP_COMMANDS[@]}"; do
      printf '%s%s' "$sep" "$(xinit_json_string "$item")"
      sep=","
    done
    printf '],"warnings":['
    sep=""
    for item in "${XINIT_SETUP_WARNINGS[@]}"; do
      printf '%s%s' "$sep" "$(xinit_json_string "$item")"
      sep=","
    done
    printf ']}\n'
    return 0
  fi
  for n in "${!XINIT_SETUP_PATH[@]}"; do
    path="${XINIT_SETUP_PATH[$n]}"
    printf '%s: %s\n' "${XINIT_SETUP_CHANGE[$n]}" "${path#"${XINIT_ROOT:-}"}"
    case "${XINIT_SETUP_CHANGE[$n]}" in
      create | update)
        if [ "${XINIT_SETUP_SECRET[$n]}" = 1 ]; then
          printf '    (a secret: its content is not shown)\n'
        else
          # What changes, as a diff against what is there.
          printf '%s\n' "${XINIT_SETUP_CONTENT[$n]}" |
            diff -u --label "${path#"${XINIT_ROOT:-}"}" --label "${path#"${XINIT_ROOT:-}"}" \
              "$([ -e "$path" ] && printf '%s' "$path" || printf /dev/null)" - | sed 's/^/    /' || true
        fi
        ;;
    esac
  done
  for n in "${!XINIT_SETUP_LINK[@]}"; do
    printf '%s: %s -> %s\n' "${XINIT_SETUP_LINK_CHANGE[$n]}" "${XINIT_SETUP_LINK[$n]}" \
      "${XINIT_SETUP_LINK_TARGET[$n]}"
  done
  for item in "${XINIT_SETUP_COMMANDS[@]}"; do
    printf 'run: %s\n' "$item"
  done
  for item in "${XINIT_SETUP_WARNINGS[@]}"; do
    printf 'warning: %s\n' "$item"
  done
  [ "$dry" = false ] || printf 'dry run: nothing was written or run\n'
}

# _xinit_setup_write <n>: write one file of the plan, in one rename.
_xinit_setup_write() {
  local n="$1" path="${XINIT_SETUP_PATH[$1]}" owner="${XINIT_SETUP_OWNER[$1]}" tmp
  mkdir -p -- "${path%/*}" || return 1
  tmp="$(mktemp -- "$path.XXXXXX")" || return 1
  if printf '%s\n' "${XINIT_SETUP_CONTENT[$n]}" >"$tmp" && chmod "${XINIT_SETUP_MODE[$n]}" -- "$tmp" &&
    { [ -z "$owner" ] || chown "$owner:$owner" -- "$tmp"; } && mv -f -- "$tmp" "$path"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}

# _xinit_setup_run <command...>: run a command of the plan, and stop when it fails. What it
# prints is only shown then.
_xinit_setup_run() {
  local output
  output="$("$@" 2>&1)" || xinit_die "setup: '$*' failed${output:+: $output}"
}

# _xinit_setup_do: carry the plan out.
_xinit_setup_do() {
  local n manifest path run lines=() user="$XINIT_SERVICE_USER" i="$XINIT_INSTANCE"
  manifest="$(_xinit_setup_manifest)"
  # The manifest first: whatever happens next, --undo knows what to remove.
  for n in "${!XINIT_SETUP_PATH[@]}"; do
    [ "${XINIT_SETUP_CHANGE[$n]}" = remove ] || lines+=("file ${XINIT_SETUP_PATH[$n]}")
  done
  for path in "${XINIT_SETUP_ENABLE[@]}"; do
    lines+=("unit $path")
  done
  for n in "${!XINIT_SETUP_LINK[@]}"; do
    [ "${XINIT_SETUP_LINK_CHANGE[$n]}" = remove ] || lines+=("link ${XINIT_SETUP_LINK[$n]}")
  done
  # What this setup no longer writes goes first: it is still in the old manifest until then.
  for n in "${!XINIT_SETUP_PATH[@]}"; do
    [ "${XINIT_SETUP_CHANGE[$n]}" != remove ] || _xinit_setup_remove "${XINIT_SETUP_PATH[$n]}"
  done
  for n in "${!XINIT_SETUP_LINK[@]}"; do
    [ "${XINIT_SETUP_LINK_CHANGE[$n]}" != remove ] || _xinit_setup_remove "${XINIT_SETUP_LINK[$n]}"
  done
  mkdir -p -- "${manifest%/*}" && printf '%s\n' "${lines[@]}" >"$manifest" ||
    xinit_die "setup: cannot write $manifest"

  # The user first: files are given to it.
  _xinit_setup_write 0 || xinit_die "setup: cannot write ${XINIT_SETUP_PATH[0]}"
  _xinit_setup_run systemd-sysusers "${XINIT_SETUP_PATH[0]}"
  for n in "${!XINIT_SETUP_PATH[@]}"; do
    [ "$n" -gt 0 ] && [ "${XINIT_SETUP_CHANGE[$n]}" != remove ] || continue
    if [ -n "${XINIT_SETUP_OWNER[$n]}" ]; then
      # Its directory: for root, and for the group of that user to enter.
      path="${XINIT_SETUP_PATH[$n]%/*}"
      mkdir -p -- "$path" && chown "root:$user" -- "$path" && chmod 0750 -- "$path" ||
        xinit_die "setup: cannot prepare $path"
    fi
    _xinit_setup_write "$n" || xinit_die "setup: cannot write ${XINIT_SETUP_PATH[$n]}"
  done
  # The runtime directory of all the instances is root's, and for the job to enter: a run of
  # xinit by root before this setup may have left it closed.
  run="$(_xinit_instance_dir RUN_DIR)"
  run="${run%/*}"
  [ ! -d "$run" ] || chmod 0755 -- "$run" || xinit_die "setup: cannot open $run to the job"
  _xinit_setup_run systemctl daemon-reload
  _xinit_setup_run systemctl enable --now "${XINIT_SETUP_ENABLE[@]}"
  # The run that writes the metrics the link leads to. The timer may have started it already:
  # this then waits for that one. How the run ends is the job's to tell, not setup's.
  [ "$XINIT_SETUP_FIRST_RUN" = false ] ||
    systemctl start "xinit-watch@$i.service" >/dev/null 2>&1 || true
  for n in "${!XINIT_SETUP_LINK[@]}"; do
    case "${XINIT_SETUP_LINK_CHANGE[$n]}" in
      create | update)
        ln -sfn -- "${XINIT_SETUP_LINK_TARGET[$n]}" "${XINIT_SETUP_LINK[$n]}" ||
          xinit_die "setup: cannot make the link ${XINIT_SETUP_LINK[$n]}"
        [ -e "${XINIT_ROOT:-}${XINIT_SETUP_LINK_TARGET[$n]}" ] ||
          XINIT_SETUP_WARNINGS+=("the periodic job has written no metrics yet in ${XINIT_SETUP_LINK_TARGET[$n]}: see 'journalctl -u xinit-watch@$i.service'")
        ;;
    esac
  done
}

# _xinit_setup_manifest_trusted <manifest>: it says what to remove, so only root may have written
# it: owned by root, and writable neither by its group nor by the others. Else xinit stops.
_xinit_setup_manifest_trusted() {
  local info
  info="$(stat -c '%u %a' -- "$1" 2>/dev/null)" || info=""
  if [ "$(id -u)" = 0 ] && [[ ! "$info" =~ ^0\ [0-7]?[0-7][0145][0145]$ ]]; then
    xinit_die "setup: $1 is not a file that only root can write: not removing what it lists"
  fi
}

# _xinit_setup_removable <path>: a file that a manifest lists may be removed: it is where setup
# writes, and no other instance uses it. A manifest is never a way to remove another file.
_xinit_setup_removable() {
  local path="$1" root="${XINIT_ROOT:-}" manifest other
  manifest="$(_xinit_setup_manifest)"
  case "$path" in
    *..*) return 1 ;;
    "$root/etc/systemd/system/"* | "$root/etc/sysusers.d/xinit.conf") ;;
    "$root/etc/logrotate.d/xinit-$XINIT_INSTANCE.conf") ;;
    "${XINIT_CONF_DIR:-/etc/xinit}/credentials/"*) ;;
    *) return 1 ;;
  esac
  for other in "${manifest%/*}"/*.manifest; do
    [ "$other" != "$manifest" ] && [ -f "$other" ] || continue
    ! grep -qxF -- "file $path" "$other" || return 1
  done
  return 0
}

# _xinit_setup_remove <path>: remove a file of setup, and its drop-in directory when it is empty.
_xinit_setup_remove() {
  rm -f -- "$1" || xinit_die "setup: cannot remove $1"
  case "$1" in *.d/50-xinit.conf) rmdir -- "${1%/*}" 2>/dev/null || true ;; esac
}

# _xinit_setup_stale: add to the plan, to be removed, what an earlier setup wrote for this
# instance and this one does not: the drop-in of another unit, the credentials of another
# database.
_xinit_setup_stale() {
  local manifest kind path planned
  manifest="$(_xinit_setup_manifest)"
  [ -f "$manifest" ] || return 0
  _xinit_setup_manifest_trusted "$manifest"
  while read -r kind path; do
    if [ "$kind" = link ]; then
      for planned in "${XINIT_SETUP_LINK[@]}"; do
        [ "$planned" != "$path" ] || continue 2
      done
      _xinit_setup_old_link "$path"
      continue
    fi
    [ "$kind" = file ] && [ -e "$path" ] || continue
    for planned in "${XINIT_SETUP_PATH[@]}"; do
      [ "$planned" != "$path" ] || continue 2
    done
    _xinit_setup_removable "$path" || continue
    _xinit_setup_file "$path" "" "" 0 ""
    XINIT_SETUP_CHANGE[${#XINIT_SETUP_PATH[@]} - 1]=remove
  done <"$manifest"
}

# _xinit_setup_undo_plan: fill the plan with what the manifest lists. Returns 1 without manifest.
_xinit_setup_undo_plan() {
  local manifest kind path
  manifest="$(_xinit_setup_manifest)"
  [ -f "$manifest" ] || return 1
  _xinit_setup_manifest_trusted "$manifest"
  while read -r kind path; do
    case "$kind" in
      unit)
        [[ "$path" =~ ^xinit-[a-z]+@[A-Za-z0-9_.-]+\.(service|timer|path)$ ]] || continue
        XINIT_SETUP_ENABLE+=("$path")
        ;;
      file)
        _xinit_setup_removable "$path" || continue
        XINIT_SETUP_PATH+=("$path")
        XINIT_SETUP_CONTENT+=("")
        XINIT_SETUP_SECRET+=(0)
        if [ -e "$path" ]; then XINIT_SETUP_CHANGE+=(remove); else XINIT_SETUP_CHANGE+=(unchanged); fi
        ;;
      link) _xinit_setup_old_link "$path" ;;
    esac
  done <"$manifest"
  return 0
}

# _xinit_setup_undo_do: remove what the plan lists.
_xinit_setup_undo_do() {
  local n unit i="$XINIT_INSTANCE"
  for unit in "${XINIT_SETUP_ENABLE[@]}"; do
    systemctl disable --now "$unit" >/dev/null 2>&1 || true
  done
  systemctl stop "xinit-watch@$i.service" "xinit-act@$i.service" "xinit-notify@$i.service" \
    "xinit-warmup@$i.service" >/dev/null 2>&1 || true
  for n in "${!XINIT_SETUP_PATH[@]}"; do
    _xinit_setup_remove "${XINIT_SETUP_PATH[$n]}"
  done
  for n in "${!XINIT_SETUP_LINK[@]}"; do
    _xinit_setup_remove "${XINIT_SETUP_LINK[$n]}"
  done
  _xinit_setup_run systemctl daemon-reload
  # A job that was stopped halfway is not left behind as a failed unit.
  systemctl reset-failed "xinit-watch@$i.service" "xinit-act@$i.service" "xinit-notify@$i.service" \
    "xinit-warmup@$i.service" >/dev/null 2>&1 || true
  rm -f -- "$(_xinit_setup_manifest)"
  rmdir -- "${XINIT_CONF_DIR:-/etc/xinit}/setup" "${XINIT_CONF_DIR:-/etc/xinit}/credentials" \
    2>/dev/null || true
}

# xinit_cmd_setup [--undo] [--dry-run] [--format text|json]: the `xinit setup` command.
xinit_cmd_setup() {
  local format=text dry=false undo=false key i="$XINIT_INSTANCE"
  while [ $# -gt 0 ]; do
    case "$1" in
      --dry-run) dry=true && shift ;;
      --undo) undo=true && shift ;;
      --format)
        [ $# -ge 2 ] || xinit_die "--format needs a value" "$XINIT_EXIT_USAGE"
        format="$2"
        shift 2
        ;;
      --format=*) format="${1#--format=}" && shift ;;
      *) xinit_die "setup: unexpected argument $1" "$XINIT_EXIT_USAGE" ;;
    esac
  done
  case "$format" in
    text | json) ;;
    *) xinit_die "setup: unknown format $format (text, json)" "$XINIT_EXIT_USAGE" ;;
  esac
  if [ "$dry" = false ] && [ "$(id -u)" != 0 ]; then
    xinit_die "setup: only root can do this (--dry-run shows what it would do)"
  fi
  # What is written is for root to change and for everyone to read, whatever the caller's umask.
  umask 022

  if [ "$undo" = true ]; then
    if ! _xinit_setup_undo_plan; then
      XINIT_SETUP_WARNINGS+=("nothing to undo: xinit setup was not run for the instance $i")
      _xinit_setup_print "$format" undo "$dry"
      return 0
    fi
    XINIT_SETUP_COMMANDS=("systemctl disable --now ${XINIT_SETUP_ENABLE[*]}" "systemctl daemon-reload")
    XINIT_SETUP_WARNINGS+=("the user $XINIT_SERVICE_USER and the state in ${XINIT_CFG[STATE_DIR]} are kept")
    [ "$dry" = true ] || _xinit_setup_undo_do
    _xinit_setup_print "$format" undo "$dry"
    return 0
  fi

  if ! xinit_layout_resolve; then
    xinit_layout_explain_missing >&2 || true
    xinit_die "setup: the installation is not known well enough: see 'xinit layout'"
  fi
  for key in UNIT CONFIG_DIR WEBAPP_DIR; do
    [ -n "${XINIT_LAYOUT[$key]-}" ] || xinit_die "setup: $key is not known: see 'xinit layout'"
  done
  _xinit_setup_plan
  _xinit_setup_compare
  _xinit_setup_stale
  XINIT_SETUP_COMMANDS=("systemd-sysusers ${XINIT_SETUP_PATH[0]#"${XINIT_ROOT:-}"}"
    "systemctl daemon-reload"
    "systemctl enable --now ${XINIT_SETUP_ENABLE[*]}")
  [ "$XINIT_SETUP_FIRST_RUN" = false ] || XINIT_SETUP_COMMANDS+=("systemctl start xinit-watch@$i.service")
  if [ -n "${XINIT_CFG[JVM_OPTS_APPEND]-}" ]; then
    XINIT_SETUP_WARNINGS+=("JVM_OPTS_APPEND applies at the next start of ${XINIT_LAYOUT[UNIT]}: restart it when it suits")
  fi
  [ "$dry" = true ] || _xinit_setup_do
  _xinit_setup_print "$format" setup "$dry"
}
