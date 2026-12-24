#!/usr/bin/env bats
# `xinit setup` and the log file of XWiki: the file that makes logrotate rotate it (XINIT-7).
# Scenario S-SETUP-04 of docs/TESTING.md, on fakes.

load helpers

# The log file of a Tomcat that is not the one of a package, and where logrotate reads.
LOG=/opt/tomcat/logs/catalina.out
SNIPPET=/etc/logrotate.d/xinit-default.conf

setup() {
  use_fixture tomcat10-pgsql
  fake logger ''
  fake systemd-sysusers ''
  fake chown ''
  # logrotate in its debug mode: it says which log files its configuration covers.
  fake logrotate 'cat "$FAKEBIN/logrotate.out" 2>/dev/null; exit 0'
  mkdir -p "$XINIT_ROOT/opt/tomcat/logs" "$XINIT_ROOT/etc/logrotate.d"
  chmod 755 "$XINIT_ROOT/opt/tomcat/logs" "$XINIT_ROOT/etc/logrotate.d"
  echo "a line" >"$XINIT_ROOT$LOG"
  printf 'LOG_SOURCE=file:%s\n' "$LOG" >"$XINIT_CONF_DIR/xinit.conf"
  # The directory of the log belongs to the user of Tomcat.
  export FAKE_OTHER_DIR="$XINIT_ROOT/opt/tomcat/logs"
}

set_up() { run --separate-stderr "$XINIT" setup --format json "$@"; }
# change_of <path under the root>: what setup did, or would do, to this file, or nothing.
change_of() { json "''.join(f['change'] for f in d['files'] if f['path'] == '$1')"; }
warnings() { json 'len(d["warnings"])'; }
# directives: what the file tells logrotate, without its comments, on one line.
directives() { grep -v '^#' "$XINIT_ROOT$SNIPPET" | tr -s ' \n' ' '; }
# logrotate_says <line>...: what the debug mode of logrotate prints.
logrotate_says() { printf '%s\n' "$@" >"$FAKEBIN/logrotate.out"; }

@test "S-SETUP-04 setup: a log file is given to logrotate, which rotates it as the owner of its directory" {
  local before
  set_up --dry-run
  [ "$status" -eq 0 ]
  [ "$(change_of "$SNIPPET")" = create ]
  [ ! -e "$XINIT_ROOT$SNIPPET" ]
  before="$(warnings)"

  set_up
  [ "$status" -eq 0 ]
  [ "$(change_of "$SNIPPET")" = create ]
  [ "$(warnings)" = "$before" ]
  [ "$(stat -c %a "$XINIT_ROOT$SNIPPET")" = 644 ]
  [ "$(directives)" = "$LOG { su tomcat adm daily rotate 14 copytruncate compress delaycompress missingok notifempty } " ]
  grep -qxF "file $XINIT_ROOT$SNIPPET" "$XINIT_CONF_DIR/setup/default.manifest"
  # logrotate was only asked what it does: in its debug mode.
  [[ "$(calls logrotate)" == "-d -- "* ]]

  # Again: nothing changes, though logrotate now knows the file.
  logrotate_says "considering log $LOG"
  set_up
  [ "$(change_of "$SNIPPET")" = unchanged ]

  set_up --undo
  [ "$status" -eq 0 ]
  [ ! -e "$XINIT_ROOT$SNIPPET" ]
}

@test "S-SETUP-04 setup: in a directory of root, logrotate rotates as root, and LOG_ROTATE_KEEP is how many it keeps" {
  unset FAKE_OTHER_DIR
  echo "LOG_ROTATE_KEEP=030" >>"$XINIT_CONF_DIR/xinit.conf"
  set_up
  [ "$(change_of "$SNIPPET")" = create ]
  [ "$(directives)" = "$LOG { daily rotate 30 copytruncate compress delaycompress missingok notifempty } " ]
}

@test "S-SETUP-04 setup: a log that logrotate already rotates gets no second entry" {
  local before
  unset FAKE_OTHER_DIR
  set_up --dry-run
  before="$(warnings)"
  logrotate_says "reading config file tomcat10" "considering log $LOG"
  set_up
  [ "$status" -eq 0 ]
  [ -z "$(change_of "$SNIPPET")" ]
  [ ! -e "$XINIT_ROOT$SNIPPET" ]
  [ "$(warnings)" = $((before + 1)) ]
}

@test "S-SETUP-04 setup: an entry that became a duplicate is removed" {
  set_up
  [ -e "$XINIT_ROOT$SNIPPET" ]
  logrotate_says "error: xinit-default.conf:4 duplicate log entry for $LOG" "considering log $LOG"
  set_up
  [ "$(change_of "$SNIPPET")" = remove ]
  [ ! -e "$XINIT_ROOT$SNIPPET" ]
}

@test "S-SETUP-04 setup: an entry made for another log file does not hide that logrotate rotates the new one" {
  local other=/opt/tomcat/logs/other.out
  set_up
  [ -e "$XINIT_ROOT$SNIPPET" ]
  # LOG_SOURCE now names a file that logrotate rotates already.
  echo "a line" >"$XINIT_ROOT$other"
  printf 'LOG_SOURCE=file:%s\n' "$other" >"$XINIT_CONF_DIR/xinit.conf"
  logrotate_says "considering log $LOG" "considering log $other"
  set_up
  [ "$status" -eq 0 ]
  [ "$(change_of "$SNIPPET")" = remove ]
  [ ! -e "$XINIT_ROOT$SNIPPET" ]

  # And one that nothing rotates: the entry is for it.
  logrotate_says "considering log $LOG"
  set_up
  [ "$(change_of "$SNIPPET")" = create ]
  [[ "$(directives)" == "$other { "* ]]
}

@test "S-SETUP-04 setup: nothing is given to logrotate for the journal, or with LOG_ROTATE_KEEP=0" {
  local before
  : >"$XINIT_CONF_DIR/xinit.conf"
  set_up --dry-run
  before="$(warnings)"
  [ -z "$(change_of "$SNIPPET")" ]
  [ -z "$(calls logrotate)" ]

  printf 'LOG_SOURCE=file:%s\nLOG_ROTATE_KEEP=0\n' "$LOG" >"$XINIT_CONF_DIR/xinit.conf"
  set_up
  [ "$status" -eq 0 ]
  [ -z "$(change_of "$SNIPPET")" ]
  [ "$(warnings)" = "$before" ]
  [ ! -e "$XINIT_ROOT$SNIPPET" ]
}

@test "S-SETUP-04 setup: LOG_ROTATE_KEEP has to be a number" {
  echo "LOG_ROTATE_KEEP=many" >>"$XINIT_CONF_DIR/xinit.conf"
  set_up
  [ "$status" -eq 3 ]
  [ ! -e "$XINIT_ROOT$SNIPPET" ]
}

@test "S-SETUP-04 setup: a path that logrotate would read in its own way is not given to it" {
  local before path
  : >"$XINIT_CONF_DIR/xinit.conf"
  set_up --dry-run
  before="$(warnings)"
  mkdir -p "$XINIT_ROOT/opt/tom cat/logs"
  for path in '/opt/tom cat/logs/catalina.out' '/opt/tomcat/logs/*.out' '/opt/tomcat/logs/../logs/catalina.out' \
    '/opt/tomcat/logs/{a,b}.out' '/opt/tomcat/logs/"x".out'; do
    printf 'LOG_SOURCE=file:%s\n' "$path" >"$XINIT_CONF_DIR/xinit.conf"
    set_up
    [ "$status" -eq 0 ] || { echo "$path: $status"; false; }
    [ -z "$(change_of "$SNIPPET")" ] || { echo "$path: planned"; false; }
    [ "$(warnings)" = $((before + 1)) ] || { echo "$path: $(warnings) warnings"; false; }
  done
  [ ! -e "$XINIT_ROOT$SNIPPET" ]
  [ -z "$(calls logrotate)" ]
}

@test "S-SETUP-04 setup: without logrotate, or where others can write, nothing is written, and setup says so" {
  local before
  : >"$XINIT_CONF_DIR/xinit.conf"
  set_up --dry-run
  before="$(warnings)"
  printf 'LOG_SOURCE=file:%s\n' "$LOG" >"$XINIT_CONF_DIR/xinit.conf"

  # The directory of the log is root's, and its group can write in it: nobody to rotate as.
  unset FAKE_OTHER_DIR
  chmod 775 "$XINIT_ROOT/opt/tomcat/logs"
  set_up --dry-run
  [ -z "$(change_of "$SNIPPET")" ]
  [ "$(warnings)" = $((before + 1)) ]
  chmod 755 "$XINIT_ROOT/opt/tomcat/logs"

  # A directory whose owner has no name.
  FAKE_OTHER_DIR="$XINIT_ROOT/opt/tomcat/logs" FAKE_OTHER_OWNER="UNKNOWN UNKNOWN" set_up --dry-run
  [ -z "$(change_of "$SNIPPET")" ]
  [ "$(warnings)" = $((before + 1)) ]

  # Others can write where logrotate reads.
  chmod 777 "$XINIT_ROOT/etc/logrotate.d"
  set_up --dry-run
  [ -z "$(change_of "$SNIPPET")" ]
  [ "$(warnings)" = $((before + 1)) ]

  # No logrotate.
  rmdir "$XINIT_ROOT/etc/logrotate.d"
  set_up
  [ "$status" -eq 0 ]
  [ -z "$(change_of "$SNIPPET")" ]
  [ "$(warnings)" = $((before + 1)) ]
  [ ! -e "$XINIT_ROOT/etc/logrotate.d" ]
}

@test "S-SETUP-04 setup: a directory of root under the directory of another user is not root's alone" {
  local before
  : >"$XINIT_CONF_DIR/xinit.conf"
  set_up --dry-run
  before="$(warnings)"
  printf 'LOG_SOURCE=file:%s\n' "$LOG" >"$XINIT_CONF_DIR/xinit.conf"
  # /opt/tomcat belongs to the user of Tomcat, who decides what /opt/tomcat/logs is.
  FAKE_OTHER_DIR="$XINIT_ROOT/opt/tomcat" set_up
  [ "$status" -eq 0 ]
  [ -z "$(change_of "$SNIPPET")" ]
  [ "$(warnings)" = $((before + 1)) ]
  [ ! -e "$XINIT_ROOT$SNIPPET" ]
}

@test "S-SETUP-04 setup: a link in the path of the log counts only when root alone can change it" {
  local before
  unset FAKE_OTHER_DIR
  : >"$XINIT_CONF_DIR/xinit.conf"
  set_up --dry-run
  before="$(warnings)"
  printf 'LOG_SOURCE=file:%s\n' "$LOG" >"$XINIT_CONF_DIR/xinit.conf"
  # /opt/tomcat is a link to the directory of a version, as often: root made it.
  mv "$XINIT_ROOT/opt/tomcat" "$XINIT_ROOT/opt/tomcat-10"
  ln -s tomcat-10 "$XINIT_ROOT/opt/tomcat"
  set_up
  [ "$(change_of "$SNIPPET")" = create ]
  [ "$(warnings)" = "$before" ]
  [[ "$(directives)" == "$LOG { daily "* ]]
  # The same link in a directory of another user leads where that user wants: no entry.
  FAKE_OTHER_DIR="$XINIT_ROOT/opt" set_up
  [ "$status" -eq 0 ]
  [ "$(change_of "$SNIPPET")" = remove ]
  [ "$(warnings)" = $((before + 1)) ]
}

@test "S-SETUP-04 setup: no entry for a log under a directory where everyone creates what is missing" {
  local before
  unset FAKE_OTHER_DIR
  : >"$XINIT_CONF_DIR/xinit.conf"
  set_up --dry-run
  before="$(warnings)"
  printf 'LOG_SOURCE=file:%s\n' "$LOG" >"$XINIT_CONF_DIR/xinit.conf"
  # As /tmp: what root made there today is someone else's after a cleanup.
  chmod 1777 "$XINIT_ROOT/opt"
  set_up
  [ "$status" -eq 0 ]
  [ -z "$(change_of "$SNIPPET")" ]
  [ "$(warnings)" = $((before + 1)) ]
  # Nor under a directory of the user of Tomcat in which a group can write.
  chmod 755 "$XINIT_ROOT/opt"
  mkdir -p "$XINIT_ROOT/opt/tomcat/logs/today"
  chmod 775 "$XINIT_ROOT/opt/tomcat/logs"
  chmod 755 "$XINIT_ROOT/opt/tomcat/logs/today"
  echo "a line" >"$XINIT_ROOT$LOG.today"
  mv "$XINIT_ROOT$LOG.today" "$XINIT_ROOT/opt/tomcat/logs/today/catalina.out"
  printf 'LOG_SOURCE=file:%s\n' /opt/tomcat/logs/today/catalina.out >"$XINIT_CONF_DIR/xinit.conf"
  FAKE_DIR_OWNER=998 set_up
  [ "$status" -eq 0 ]
  [ -z "$(change_of "$SNIPPET")" ]
}

@test "S-SETUP-04 setup: logrotate never works with the group of root" {
  # The directory of the log belongs to the user of Tomcat, and to the group of root.
  export FAKE_OTHER_OWNER="tomcat root"
  fake id 'case "$1" in -u) echo 0 ;; -gn) echo tomcat ;; *) echo root ;; esac'
  set_up
  [ "$(change_of "$SNIPPET")" = create ]
  [[ "$(directives)" == "$LOG { su tomcat tomcat daily "* ]]

  # A user whose group is the one of root: nothing to work as.
  fake id 'case "$1" in -u) echo 0 ;; *) echo root ;; esac'
  set_up
  [ "$(change_of "$SNIPPET")" = remove ]
  [ ! -e "$XINIT_ROOT$SNIPPET" ]
}

@test "S-SETUP-04 setup: the periodic job is given the group that reads the log file, or setup says it cannot read it" {
  local before
  unset FAKE_OTHER_DIR
  set_up --dry-run
  before="$(warnings)"
  # Readable by its group only, as what a Tomcat installed by hand writes.
  chmod 640 "$XINIT_ROOT$LOG"
  FAKE_GROUP=tomcat set_up
  [ "$status" -eq 0 ]
  [ "$(warnings)" = "$before" ]
  grep -q '^SupplementaryGroups=.*tomcat' "$XINIT_ROOT/etc/systemd/system/xinit-watch@default.service"
  # By its owner only: the job cannot be given that.
  chmod 600 "$XINIT_ROOT$LOG"
  FAKE_GROUP=tomcat set_up
  [ "$status" -eq 0 ]
  [ "$(warnings)" = $((before + 1)) ]
}

@test "S-SETUP-04 setup: the entry of another instance is not one that --undo removes" {
  set_up
  [ -e "$XINIT_ROOT$SNIPPET" ]
  # A manifest that lists the entry of another instance.
  echo "file $XINIT_ROOT/etc/logrotate.d/xinit-other.conf" >>"$XINIT_CONF_DIR/setup/default.manifest"
  echo "other" >"$XINIT_ROOT/etc/logrotate.d/xinit-other.conf"
  echo "theirs" >"$XINIT_ROOT/etc/logrotate.d/tomcat10"
  set_up --undo
  [ "$status" -eq 0 ]
  [ ! -e "$XINIT_ROOT$SNIPPET" ]
  [ -e "$XINIT_ROOT/etc/logrotate.d/xinit-other.conf" ]
  [ -e "$XINIT_ROOT/etc/logrotate.d/tomcat10" ]
}
