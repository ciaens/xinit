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
# Notifications: what xinit tells the administrator. Sourced, never executed.
#
# A notification is always a line in the system log, with fields to search it by
# (`journalctl XINIT_EVENT=restart`). With MAIL set, it is also a mail, which curl sends to
# MAIL_SMTP_URL: the periodic job may gain no privilege, and the sendmail of a mail server needs
# one. With a credentials file for a webhook, it is also a request to that URL.
# The events: restart, flapping, failing, cannot-check, crash, maintenance, report.

# Who gets the mails: addresses separated by spaces or commas. Empty: no mail.
xinit_config_define MAIL ""
# The sender. Default: xinit@<host name>.
xinit_config_define MAIL_FROM ""
# The mail server: smtp://host[:port], or smtps://host[:port] for TLS from the first byte.
xinit_config_define MAIL_SMTP_URL smtp://localhost:25
# STARTTLS on an smtp:// server. yes: required. no: never. auto: required when xinit logs in, so
# that the password is not sent in clear.
xinit_config_define MAIL_SMTP_TLS auto
# A netrc file with the login and password of the mail server. By default,
# $XINIT_CONF_DIR/credentials/smtp.netrc when it exists.
xinit_config_define MAIL_SMTP_NETRC
# A report larger than this, in kilobytes, is not attached. 0: never attach.
xinit_config_define MAIL_ATTACH_MAX 5000
# What a webhook is sent. generic: JSON with every field. slack: a text, for Slack and
# Mattermost. matrix: a text, for the room of a Matrix server.
xinit_config_define WEBHOOK_FORMAT generic
# The file with the URL of the webhook on its first line, and the HTTP headers to send with it on
# the next ones. By default, $XINIT_CONF_DIR/credentials/webhook when it exists.
xinit_config_define WEBHOOK_CREDENTIALS
# The same notification is not sent again within this time, by mail or to the webhook.
xinit_config_define NOTIFY_REPEAT 1h

# Seconds after which a mail, or a request to a webhook, that does not end is given up.
XINIT_NOTIFY_TIMEOUT=30
# A text for a chat is cut at this length, and the summary for another receiver at that one.
XINIT_NOTIFY_TEXT_MAX=3000
XINIT_NOTIFY_SUMMARY_MAX=50000

# The configuration, once xinit_notify_config has read it: HOST, FROM, URL, TLS (true, false),
# NETRC, ATTACH_MAX, REPEAT (seconds), HOOK_URL (empty: no webhook), HOOK_FORMAT, ERROR.
# What a caller sets for one notification, after xinit_notify_reset:
#   TITLE      what the subject says happened (default: the event)
#   CHECKS     the checks it is about, separated by spaces
#   STATUS     the status of the checks of this run
#   OOM        true: the subject starts with [OOM]
#   BODY       the text after the message: the summary of a report
#   ATTACH     an archive to attach, and ATTACH_NAME, its name in the mail
#   REPORT     where the report is stored
#   SIGNATURE  what makes two notifications of an event the same (default: CHECKS)
#   UNLIMITED  true: sent whatever was sent before
#   NOW        the time it is remembered at (default: when it is sent)
# What a notification sets: MAIL and WEBHOOK (off, sent, held, failed), with ERROR and
# WEBHOOK_ERROR when they failed.
declare -gA XINIT_NOTIFY=()
# The addresses the mails go to.
XINIT_NOTIFY_RCPT=()
# The HTTP headers that go with a request to the webhook.
XINIT_NOTIFY_HOOK_HEADERS=()
# What was notified, as stored: SENT_<EVENT>="<time> <mails held back since> <signature>".
declare -gA XINIT_NOTIFY_STATE=()

# xinit_notify_config: read the configuration of the notifications. Returns 1 when a value is
# wrong, with the reason in XINIT_NOTIFY[ERROR].
xinit_notify_config() {
  local host="${HOSTNAME:-}"
  XINIT_NOTIFY=([ERROR]="" [MAIL]=off [WEBHOOK]=off [HOOK_URL]="")
  XINIT_NOTIFY_RCPT=()
  XINIT_NOTIFY_HOOK_HEADERS=()
  if ! XINIT_NOTIFY[REPEAT]="$(xinit_duration_seconds "${XINIT_CFG[NOTIFY_REPEAT]-}")"; then
    XINIT_NOTIFY[ERROR]="NOTIFY_REPEAT is not a duration: ${XINIT_CFG[NOTIFY_REPEAT]-}"
    return 1
  fi
  # The name goes in a mail and after the URL of the mail server.
  host="${host//[^A-Za-z0-9.-]/}"
  host="${host#"${host%%[A-Za-z0-9]*}"}"
  XINIT_NOTIFY[HOST]="${host:-localhost}"
  _xinit_notify_config_mail && _xinit_notify_config_webhook
}

# _xinit_notify_config_mail: the part of xinit_notify_config about the mail.
_xinit_notify_config_mail() {
  local address list=() netrc
  local re_address='^[A-Za-z0-9][A-Za-z0-9._%+-]*@[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$'
  local re_url='^smtps?://(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?)(:[0-9]{1,5})?/?$'
  # No pathname expansion: read splits, the shell does not.
  read -r -a list < <(printf '%s\n' "${XINIT_CFG[MAIL]//,/ }") || true
  [ "${#list[@]}" -gt 0 ] || return 0
  for address in "${list[@]}"; do
    if [[ ! "$address" =~ $re_address ]] || [ "${#address}" -gt 254 ]; then
      XINIT_NOTIFY[ERROR]="MAIL: $(xinit_state_text "$address" 80) is not a mail address"
      return 1
    fi
    [[ " ${XINIT_NOTIFY_RCPT[*]} " == *" $address "* ]] || XINIT_NOTIFY_RCPT+=("$address")
  done
  XINIT_NOTIFY[FROM]="${XINIT_CFG[MAIL_FROM]:-xinit@${XINIT_NOTIFY[HOST]}}"
  if [[ ! "${XINIT_NOTIFY[FROM]}" =~ $re_address ]] || [ "${#XINIT_NOTIFY[FROM]}" -gt 254 ]; then
    XINIT_NOTIFY[ERROR]="MAIL_FROM is not a mail address: $(xinit_state_text "${XINIT_NOTIFY[FROM]}" 80)"
    return 1
  fi
  XINIT_NOTIFY[URL]="${XINIT_CFG[MAIL_SMTP_URL]-}"
  if [[ ! "${XINIT_NOTIFY[URL]}" =~ $re_url ]]; then
    XINIT_NOTIFY[ERROR]="MAIL_SMTP_URL has to be smtp://host[:port] or smtps://host[:port]: $(xinit_state_text "${XINIT_NOTIFY[URL]}" 80)"
    return 1
  fi
  XINIT_NOTIFY[URL]="${XINIT_NOTIFY[URL]%/}"
  if ! XINIT_NOTIFY[ATTACH_MAX]="$(xinit_config_number MAIL_ATTACH_MAX)"; then
    XINIT_NOTIFY[ERROR]="MAIL_ATTACH_MAX has to be a number of kilobytes: ${XINIT_CFG[MAIL_ATTACH_MAX]-}"
    return 1
  fi
  netrc="${XINIT_CFG[MAIL_SMTP_NETRC]-}"
  if [ -n "$netrc" ]; then
    # curl reads the path between double quotes.
    if [[ "$netrc" != /* || "$netrc" == *[\"\\[:cntrl:]]* ]] || [ ! -f "$netrc" ] || [ ! -r "$netrc" ]; then
      XINIT_NOTIFY[ERROR]="MAIL_SMTP_NETRC has to be a file this user can read: $(xinit_state_text "$netrc" 200)"
      return 1
    fi
  else
    netrc="${XINIT_CONF_DIR:-/etc/xinit}/credentials/smtp.netrc"
    if [[ "$netrc" == *[\"\\[:cntrl:]]* ]] || [ ! -f "$netrc" ] || [ ! -r "$netrc" ]; then
      netrc=""
    fi
  fi
  XINIT_NOTIFY[NETRC]="$netrc"
  case "${XINIT_CFG[MAIL_SMTP_TLS]-}" in
    yes) XINIT_NOTIFY[TLS]=true ;;
    no) XINIT_NOTIFY[TLS]=false ;;
    auto)
      XINIT_NOTIFY[TLS]=false
      [ -z "$netrc" ] || XINIT_NOTIFY[TLS]=true
      ;;
    *)
      XINIT_NOTIFY[ERROR]="MAIL_SMTP_TLS has to be auto, yes or no: ${XINIT_CFG[MAIL_SMTP_TLS]-}"
      return 1
      ;;
  esac
}

# _xinit_notify_config_webhook: the part of xinit_notify_config about the webhook. xinit reads
# the credentials file itself, and checks each line before curl is given it. The URL is a secret:
# no error shows it.
_xinit_notify_config_webhook() {
  local file="${XINIT_CFG[WEBHOOK_CREDENTIALS]-}" format="${XINIT_CFG[WEBHOOK_FORMAT]-}"
  local line name count=0 url=""
  # What a URL is made of, without what curl reads in its options file as the end of a value.
  local re_url='^https?://[][A-Za-z0-9._~:/?#@!$&()*+,;=%-]+$'
  local re_header='^[A-Za-z0-9][A-Za-z0-9-]*: ?[^[:cntrl:]]*$'
  local re_matrix='^[^?#]+/send/m\.room\.message$'
  case "$format" in
    generic | slack | matrix) XINIT_NOTIFY[HOOK_FORMAT]="$format" ;;
    *)
      XINIT_NOTIFY[ERROR]="WEBHOOK_FORMAT has to be generic, slack or matrix: $(xinit_state_text "$format" 80)"
      return 1
      ;;
  esac
  if [ -n "$file" ]; then
    if [[ "$file" != /* ]] || [ ! -f "$file" ] || [ ! -r "$file" ]; then
      XINIT_NOTIFY[ERROR]="WEBHOOK_CREDENTIALS has to be a file this user can read: $(xinit_state_text "$file" 200)"
      return 1
    fi
  else
    file="${XINIT_CONF_DIR:-/etc/xinit}/credentials/webhook"
    [ -f "$file" ] && [ -r "$file" ] || return 0
  fi
  name="$(xinit_state_text "$file" 200)"
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$'\r'}"
    case "$line" in "" | "#"*) continue ;; esac
    count=$((count + 1))
    if [ "$count" -eq 1 ]; then
      url="$line"
    elif [ "$count" -gt 11 ] || [ "${#line}" -gt 4000 ] || [[ ! "$line" =~ $re_header ]]; then
      XINIT_NOTIFY[ERROR]="$name: after the URL, each line has to be an HTTP header (Name: value), and there are 10 at most"
      return 1
    else
      XINIT_NOTIFY_HOOK_HEADERS+=("$line")
    fi
  done <"$file"
  if [ "${#url}" -gt 2000 ] || [[ ! "$url" =~ $re_url ]]; then
    XINIT_NOTIFY[ERROR]="$name: the first line has to be the URL of the webhook (http:// or https://)"
    return 1
  fi
  if [ "$format" = matrix ]; then
    url="${url%/}"
    if [[ ! "$url" =~ $re_matrix ]]; then
      XINIT_NOTIFY[ERROR]="$name: with WEBHOOK_FORMAT=matrix, the URL has to end with /send/m.room.message"
      return 1
    fi
  fi
  XINIT_NOTIFY[HOOK_URL]="$url"
}

# xinit_notify_reset: forget what was set for the last notification.
xinit_notify_reset() {
  local key
  for key in TITLE CHECKS STATUS OOM BODY ATTACH ATTACH_NAME REPORT SIGNATURE UNLIMITED NOW; do
    unset "XINIT_NOTIFY[$key]"
  done
  XINIT_NOTIFY[MAIL]=off
  XINIT_NOTIFY[WEBHOOK]=off
  XINIT_NOTIFY[ERROR]=""
  XINIT_NOTIFY[WEBHOOK_ERROR]=""
}

# xinit_notify_oom: the oom check of this run found an out-of-memory error.
xinit_notify_oom() {
  local i
  for i in "${!XINIT_RESULT_CHECK[@]}"; do
    [ "${XINIT_RESULT_CHECK[$i]}" = oom ] || continue
    case "${XINIT_RESULT_STATUS[$i]}" in warn | crit) return 0 ;; esac
  done
  return 1
}

# xinit_notify_journal <event> <message>: the line in the system log, with its fields. Best
# effort, as xinit_log_journal.
xinit_notify_journal() {
  local event="$1" text priority=5 fields=()
  text="$(xinit_state_text "instance $XINIT_INSTANCE: notification ($event): $2" 2000)"
  if xinit_journal_is_output; then
    printf 'xinit: %s\n' "$text" >&2
    return 0
  fi
  command -v logger >/dev/null || return 0
  case "$event" in maintenance | report) ;; *) priority=4 ;; esac
  fields=("MESSAGE=$text" "SYSLOG_IDENTIFIER=xinit" "PRIORITY=$priority"
    "XINIT_INSTANCE=$XINIT_INSTANCE" "XINIT_EVENT=$event")
  [ -z "${XINIT_NOTIFY[CHECKS]-}" ] ||
    fields+=("XINIT_CHECK=$(xinit_state_text "${XINIT_NOTIFY[CHECKS]}" 200)")
  [ -z "${XINIT_NOTIFY[STATUS]-}" ] ||
    fields+=("XINIT_STATUS=$(xinit_state_text "${XINIT_NOTIFY[STATUS]}" 20)")
  if ! printf '%s\n' "${fields[@]}" | logger --journald 2>/dev/null; then
    # A logger that knows no fields.
    logger -t xinit -- "$text" 2>/dev/null || true
  fi
}

# xinit_notify_state_file: print the path of the file that holds what was notified.
xinit_notify_state_file() { printf '%s/notify\n' "$(xinit_state_dir)"; }

# _xinit_notify_key <event>: print the key of an event in the state.
_xinit_notify_key() {
  local key="${1^^}"
  printf 'SENT_%s\n' "${key//-/_}"
}

# xinit_notify_recent <event> <signature> <seconds> <now>: this event was notified, with this
# signature, less than the seconds ago. Sets XINIT_NOTIFY[LAST_TIME] and [LAST_HELD], which are
# 0 when it never was. Root reads no state that belongs to another user: it remembers nothing.
xinit_notify_recent() {
  local key value time held signature
  local re='^([0-9]{1,12}) ([0-9]{1,9}) ?(.*)$'
  XINIT_NOTIFY[LAST_TIME]=0
  XINIT_NOTIFY[LAST_HELD]=0
  xinit_state_is_mine || return 1
  xinit_state_read "$(xinit_notify_state_file)" XINIT_NOTIFY_STATE || return 1
  key="$(_xinit_notify_key "$1")"
  value="${XINIT_NOTIFY_STATE[$key]-}"
  [[ "$value" =~ $re ]] || return 1
  time="$((10#${BASH_REMATCH[1]}))" held="$((10#${BASH_REMATCH[2]}))" signature="${BASH_REMATCH[3]}"
  [ "$signature" = "$(xinit_state_text "$2" 200)" ] || return 1
  XINIT_NOTIFY[LAST_TIME]="$time"
  XINIT_NOTIFY[LAST_HELD]="$held"
  [ "$(($4 - time))" -lt "$3" ] && [ "$4" -ge "$time" ]
}

# xinit_notify_remember <event> <signature> <time> <mails held back>: store that this event was
# notified. Returns 1 when that fails: the next one is then notified again.
xinit_notify_remember() {
  local key lines=() name
  xinit_state_is_mine || return 1
  key="$(_xinit_notify_key "$1")"
  xinit_state_read "$(xinit_notify_state_file)" XINIT_NOTIFY_STATE || true
  XINIT_NOTIFY_STATE[$key]="$3 $4 $(xinit_state_text "$2" 200)"
  for name in "${!XINIT_NOTIFY_STATE[@]}"; do
    [[ "$name" == SENT_* ]] && lines+=("$name=${XINIT_NOTIFY_STATE[$name]}")
  done
  xinit_state_write "$(xinit_notify_state_file)" "${lines[@]}"
}

# _xinit_notify_cleanup: remove the temporary directory of a mail or of a request, if there is
# one.
_xinit_notify_cleanup() {
  local work="${XINIT_NOTIFY[WORK]-}"
  XINIT_NOTIFY[WORK]=""
  case "$work" in
    */xinit-mail.* | */xinit-hook.*) [ ! -d "$work" ] || rm -rf -- "$work" ;;
  esac
  return 0
}

# _xinit_notify_workdir <mail|hook>: create a temporary directory that only its owner can read,
# and set XINIT_NOTIFY[WORK] to it. It is removed when xinit ends, or by _xinit_notify_cleanup.
_xinit_notify_workdir() {
  local work old_umask
  old_umask="$(umask)"
  umask 077
  work="$(mktemp -d -- "${TMPDIR:-/tmp}/xinit-$1.XXXXXX" 2>/dev/null)" || work=""
  umask "$old_umask"
  # curl reads a path between double quotes.
  [ -n "$work" ] && [[ "$work" != *[\"\\[:cntrl:]]* ]] || return 1
  XINIT_NOTIFY[WORK]="$work"
  xinit_on_exit _xinit_notify_cleanup
}

# _xinit_notify_subject: print the line that says it all: the subject of a mail.
_xinit_notify_subject() {
  local subject="[xinit] "
  [ "${XINIT_NOTIFY[OOM]-}" != true ] || subject+="[OOM] "
  subject+="$XINIT_INSTANCE on ${XINIT_NOTIFY[HOST]}: ${XINIT_NOTIFY[TITLE]:-$1}"
  [ -z "${XINIT_NOTIFY[CHECKS]-}" ] || subject+=" (${XINIT_NOTIFY[CHECKS]// /, })"
  _xinit_notify_ascii "$subject" 200
}

# _xinit_notify_ascii <text> <max length>: print it as a mail header can hold it.
_xinit_notify_ascii() {
  local LC_ALL=C text="$1"
  text="${text//[^[:print:]]/?}"
  printf '%s\n' "${text:0:$2}"
}

# _xinit_notify_body <event> <message> <note about the report>: print the text of a mail.
_xinit_notify_body() {
  local message="$2" note="$3" now held="${XINIT_NOTIFY[LAST_HELD]:-0}"
  now="$(xinit_now)"
  printf '%s\n\n' "$message"
  printf 'Instance: %s\nHost: %s\n' "$XINIT_INSTANCE" "${XINIT_NOTIFY[HOST]}"
  TZ=UTC printf 'Time: %(%Y-%m-%d %H:%M:%S)T UTC\n' "$now"
  if [ "$held" -gt 0 ]; then
    TZ=UTC printf 'Not mailed since %(%Y-%m-%d %H:%M:%S)T UTC: %s notifications like this one.\n' \
      "${XINIT_NOTIFY[LAST_TIME]}" "$held"
  fi
  [ -z "$note" ] || printf '%s\n' "$note"
  [ -z "${XINIT_NOTIFY[BODY]-}" ] || printf '\n%s\n' "${XINIT_NOTIFY[BODY]}"
}

# _xinit_notify_message <event> <message>: print a whole mail, headers first. An attachment
# goes after the text, in base64.
_xinit_notify_message() {
  local event="$1" message="$2" now address sep=""
  local attach="${XINIT_NOTIFY[ATTACH]-}" name size note="" boundary=""
  now="$(xinit_now)"
  if [ -n "${XINIT_NOTIFY[REPORT]-}" ]; then
    note="Report: ${XINIT_NOTIFY[REPORT]}"
  fi
  if [ -n "$attach" ]; then
    size="$(wc -c <"$attach" 2>/dev/null)" || size=""
    if [[ ! "$size" =~ ^[0-9]+$ ]]; then
      note+="${note:+ }(not attached: it cannot be read)"
      attach=""
    elif [ "$size" -gt "$((XINIT_NOTIFY[ATTACH_MAX] * 1024))" ]; then
      note+="${note:+ }(not attached: $((size / 1024)) kB is more than MAIL_ATTACH_MAX)"
      attach=""
    else
      note+="${note:+ }(attached)"
    fi
  fi
  printf 'From: xinit <%s>\n' "${XINIT_NOTIFY[FROM]}"
  printf 'To:'
  for address in "${XINIT_NOTIFY_RCPT[@]}"; do
    printf '%s %s' "$sep" "$address"
    sep=$',\n'
  done
  printf '\nSubject: %s\n' "$(_xinit_notify_subject "$event")"
  LC_ALL=C printf 'Date: %(%a, %d %b %Y %H:%M:%S %z)T\n' "$now"
  printf 'Message-ID: <%s.%s.%s@%s>\n' "$now" "$$" "$RANDOM$RANDOM" "${XINIT_NOTIFY[HOST]}"
  printf 'MIME-Version: 1.0\nAuto-Submitted: auto-generated\n'
  printf 'X-Xinit-Instance: %s\nX-Xinit-Event: %s\n' "$XINIT_INSTANCE" "$(_xinit_notify_ascii "$event" 40)"
  if [ -n "$attach" ]; then
    boundary="xinit-$now-$$-$RANDOM$RANDOM$RANDOM"
    printf 'Content-Type: multipart/mixed; boundary="%s"\n\n--%s\n' "$boundary" "$boundary"
  fi
  printf 'Content-Type: text/plain; charset=UTF-8\nContent-Transfer-Encoding: 8bit\n\n'
  # A line of a mail holds 998 characters at most, and what a remote user can have written in
  # the log reaches no mail reader as a control character.
  _xinit_notify_body "$event" "$message" "$note" |
    LC_ALL=C tr '\000-\011\013-\037\177' '[ *]' | LC_ALL=C cut -c 1-900
  [ -n "$attach" ] || return 0
  name="$(_xinit_notify_ascii "${XINIT_NOTIFY[ATTACH_NAME]:-report.tar.gz}" 100)"
  name="${name//[^A-Za-z0-9._-]/_}"
  printf '\n--%s\nContent-Type: application/gzip; name="%s"\n' "$boundary" "$name"
  printf 'Content-Transfer-Encoding: base64\nContent-Disposition: attachment; filename="%s"\n\n' "$name"
  base64 <"$attach" || return 1
  printf '%s\n' "--$boundary--"
}

# _xinit_notify_send_mail <event> <message>: send the mail. Returns 1 when that fails, with the
# reason in XINIT_NOTIFY[ERROR].
_xinit_notify_send_mail() {
  local work file address error rc=0 old_umask
  if ! command -v curl >/dev/null 2>&1; then
    XINIT_NOTIFY[ERROR]="curl is not installed"
    return 1
  fi
  if ! _xinit_notify_workdir mail; then
    XINIT_NOTIFY[ERROR]="cannot create a temporary directory in $(xinit_state_text "${TMPDIR:-/tmp}" 200)"
    return 1
  fi
  work="${XINIT_NOTIFY[WORK]}"
  file="$work/message"
  old_umask="$(umask)"
  umask 077
  # A mail has lines that end with CR LF: curl sends them as they are.
  if ! _xinit_notify_message "$1" "$2" | sed 's/$/\r/' >"$file"; then
    umask "$old_umask"
    _xinit_notify_cleanup
    XINIT_NOTIFY[ERROR]="cannot write the mail in $(xinit_state_text "$work" 200)"
    return 1
  fi
  umask "$old_umask"
  # Nothing goes on the command line: curl reads its options from its standard input. -q comes
  # first: the ~/.curlrc of the user must not change the request. The name after the URL is the
  # one curl gives the server: without it, that would be the name of the file.
  error="$({
    printf 'url = "%s/%s"\n' "${XINIT_NOTIFY[URL]}" "${XINIT_NOTIFY[HOST]}"
    printf 'mail-from = "%s"\n' "${XINIT_NOTIFY[FROM]}"
    for address in "${XINIT_NOTIFY_RCPT[@]}"; do
      printf 'mail-rcpt = "%s"\n' "$address"
    done
    printf 'upload-file = "%s"\n' "$file"
    [ -z "${XINIT_NOTIFY[NETRC]}" ] || printf 'netrc-file = "%s"\n' "${XINIT_NOTIFY[NETRC]}"
    [ "${XINIT_NOTIFY[TLS]}" != true ] || printf 'ssl-reqd\n'
  } | curl -q -sS --max-time "$XINIT_NOTIFY_TIMEOUT" --config - 2>&1 >/dev/null)" || rc=$?
  _xinit_notify_cleanup
  [ "$rc" -ne 0 ] || return 0
  error="${error%%$'\n'*}"
  XINIT_NOTIFY[ERROR]="$(xinit_state_text "curl failed with status $rc${error:+: ${error#curl: (*) }}" 300)"
  return 1
}

# _xinit_notify_clean <max bytes>: print the standard input as a receiver of JSON can take it:
# no control character but the end of a line, no more than the bytes, and nothing that is not
# UTF-8, which a text cut in the middle of a character would be.
_xinit_notify_clean() {
  LC_ALL=C tr '\000-\011\013-\037\177' '[ *]' | head -c "$1" | {
    if command -v iconv >/dev/null 2>&1; then
      iconv -c -f UTF-8 -t UTF-8 2>/dev/null
    else
      LC_ALL=C tr -cd '\012\040-\176'
    fi
  } || true
}

# _xinit_notify_bytes <text>: print its length in bytes, whatever the locale.
_xinit_notify_bytes() {
  local LC_ALL=C
  printf '%s\n' "${#1}"
}

# _xinit_notify_text <event> <message>: print the text for a chat: the subject of the mail, what
# happened, the results of the checks and where the report is. The summary of the report is too
# long for a chat.
_xinit_notify_text() {
  local held="${XINIT_NOTIFY[LAST_HELD]:-0}"
  _xinit_notify_subject "$1"
  printf '%s\n' "$2"
  if [ "$held" -gt 0 ]; then
    TZ=UTC printf 'Not sent since %(%Y-%m-%d %H:%M:%S)T UTC: %s notifications like this one.\n' \
      "${XINIT_NOTIFY[LAST_TIME]}" "$held"
  fi
  [ "${#XINIT_RESULT_CHECK[@]}" -eq 0 ] || xinit_results_print text
  [ -z "${XINIT_NOTIFY[REPORT]-}" ] || printf 'Report: %s\n' "${XINIT_NOTIFY[REPORT]}"
}

# _xinit_notify_payload <event> <message>: print what the webhook is sent, in its format.
_xinit_notify_payload() {
  local event="$1" message="$2" text first rest name sep="" report=null status=null oom=false
  # Quoted replacements: bash 5.2 otherwise reads & in a replacement as "the matched text".
  local amp='&amp;' lt='&lt;' gt='&gt;'
  if [ "${XINIT_NOTIFY[HOOK_FORMAT]}" = generic ]; then
    [ -z "${XINIT_NOTIFY[REPORT]-}" ] || report="$(xinit_json_string "${XINIT_NOTIFY[REPORT]}")"
    [ -z "${XINIT_NOTIFY[STATUS]-}" ] ||
      status="$(xinit_json_string "$(xinit_state_text "${XINIT_NOTIFY[STATUS]}" 20)")"
    [ "${XINIT_NOTIFY[OOM]-}" != true ] || oom=true
    printf '{"instance":%s,"host":%s,"event":%s,"title":%s,"subject":%s,"message":%s,"checks":[' \
      "$(xinit_json_string "$XINIT_INSTANCE")" "$(xinit_json_string "${XINIT_NOTIFY[HOST]}")" \
      "$(xinit_json_string "$(_xinit_notify_ascii "$event" 40)")" \
      "$(xinit_json_string "$(_xinit_notify_ascii "${XINIT_NOTIFY[TITLE]:-$event}" 200)")" \
      "$(xinit_json_string "$(_xinit_notify_subject "$event")")" \
      "$(xinit_json_string "$(printf '%s' "$message" | _xinit_notify_clean "$XINIT_NOTIFY_TEXT_MAX")")"
    for name in ${XINIT_NOTIFY[CHECKS]-}; do
      printf '%s%s' "$sep" "$(xinit_json_string "$(_xinit_notify_ascii "$name" 40)")"
      sep=","
    done
    TZ=UTC printf '],"status":%s,"oom":%s,"time":"%(%Y-%m-%dT%H:%M:%SZ)T","held":%s,"report":%s,"summary":%s}\n' \
      "$status" "$oom" "$(xinit_now)" "${XINIT_NOTIFY[LAST_HELD]:-0}" "$report" \
      "$(xinit_json_string "$(printf '%s' "${XINIT_NOTIFY[BODY]-}" | _xinit_notify_clean "$XINIT_NOTIFY_SUMMARY_MAX")")"
    return 0
  fi
  # Cleaned first: what is removed does not count for the length.
  text="$(_xinit_notify_text "$event" "$message" | _xinit_notify_clean "$((XINIT_NOTIFY_TEXT_MAX * 4))")"
  if [ "$(_xinit_notify_bytes "$text")" -gt "$XINIT_NOTIFY_TEXT_MAX" ]; then
    text="$(printf '%s' "$text" | _xinit_notify_clean "$XINIT_NOTIFY_TEXT_MAX")"$'\n'"[cut]"
  fi
  if [ "${XINIT_NOTIFY[HOOK_FORMAT]}" = matrix ]; then
    # Plain text: a Matrix client reads no markup in it.
    printf '{"msgtype":"m.text","body":%s}\n' "$(xinit_json_string "$text")"
    return 0
  fi
  # Slack and Mattermost read markup in a text, and part of this one comes from the log of
  # XWiki, where a remote user can have a line written. The three characters Slack asks to
  # replace are replaced, and what follows the first line is in a block that is shown as it is.
  text="${text//&/"$amp"}"
  text="${text//</"$lt"}"
  text="${text//>/"$gt"}"
  text="${text//\`/\'}"
  first="${text%%$'\n'*}"
  rest="${text#"$first"}"
  rest="${rest#$'\n'}"
  if [ -n "$rest" ]; then
    text="$first"$'\n```\n'"$rest"$'\n```'
  fi
  printf '{"text":%s}\n' "$(xinit_json_string "$text")"
}

# _xinit_notify_send_webhook <event> <message>: send the request to the webhook. Returns 1 when
# that fails, with the reason in XINIT_NOTIFY[WEBHOOK_ERROR]: never the URL, which is a secret.
_xinit_notify_send_webhook() {
  local work file url="${XINIT_NOTIFY[HOOK_URL]}" header headers=() code="" error="" rc=0 old_umask
  # What curl reads between double quotes.
  local bs='\\' dq='\"'
  if ! command -v curl >/dev/null 2>&1; then
    XINIT_NOTIFY[WEBHOOK_ERROR]="curl is not installed"
    return 1
  fi
  if ! _xinit_notify_workdir hook; then
    XINIT_NOTIFY[WEBHOOK_ERROR]="cannot create a temporary directory in $(xinit_state_text "${TMPDIR:-/tmp}" 200)"
    return 1
  fi
  work="${XINIT_NOTIFY[WORK]}"
  file="$work/payload"
  old_umask="$(umask)"
  umask 077
  if ! _xinit_notify_payload "$1" "$2" >"$file"; then
    umask "$old_umask"
    _xinit_notify_cleanup
    XINIT_NOTIFY[WEBHOOK_ERROR]="cannot write the request in $(xinit_state_text "$work" 200)"
    return 1
  fi
  umask "$old_umask"
  # Matrix takes a message once per transaction: each request names its own.
  [ "${XINIT_NOTIFY[HOOK_FORMAT]}" != matrix ] || url+="/xinit-$(xinit_now)-$$-$RANDOM$RANDOM"
  for header in "${XINIT_NOTIFY_HOOK_HEADERS[@]}"; do
    header="${header//\\/"$bs"}"
    headers+=("${header//\"/"$dq"}")
  done
  # Nothing goes on the command line: curl reads its options from its standard input, the URL
  # first of all. -q comes first: the ~/.curlrc of the user must not change the request. curl
  # follows no redirection, and prints the status of the answer, which is all xinit reads of it.
  code="$({
    printf 'url = "%s"\n' "$url"
    printf 'globoff\nproto = "=http,https"\n'
    [ "${XINIT_NOTIFY[HOOK_FORMAT]}" != matrix ] || printf 'request = "PUT"\n'
    printf 'header = "Content-Type: application/json"\n'
    [ "${#headers[@]}" -eq 0 ] || printf 'header = "%s"\n' "${headers[@]}"
    printf 'data-binary = "@%s"\n' "$file"
    printf 'output = "/dev/null"\nwrite-out = "%%{http_code}"\n'
  } | curl -q -sS --max-time "$XINIT_NOTIFY_TIMEOUT" --config - 2>"$work/error")" || rc=$?
  IFS= read -r error <"$work/error" || true
  _xinit_notify_cleanup
  if [ "$rc" -ne 0 ]; then
    error="${error#curl: (*) }"
    error="${error//"${XINIT_NOTIFY[HOOK_URL]}"/(the URL)}"
    XINIT_NOTIFY[WEBHOOK_ERROR]="$(xinit_state_text "curl failed with status $rc${error:+: $error}" 300)"
    return 1
  fi
  [[ "$code" =~ ^2[0-9][0-9]$ ]] && return 0
  [[ "$code" =~ ^[0-9]{3}$ ]] || code="nothing that is an HTTP status"
  XINIT_NOTIFY[WEBHOOK_ERROR]="the server answered $code"
  return 1
}

# xinit_notify_deliver <event> <message>: send a notification by mail and to the webhook,
# unless the same was sent less than NOTIFY_REPEAT ago. One that a single channel took counts as
# sent. Sets XINIT_NOTIFY[MAIL] and [WEBHOOK]. Returns 1 when a channel failed, with the reason
# in XINIT_NOTIFY[ERROR] for the mail and [WEBHOOK_ERROR] for the webhook: it never ends xinit.
xinit_notify_deliver() {
  local event="$1" message="$2" now signature limited=true mail=false hook=false sent=false rc=0
  XINIT_NOTIFY[MAIL]=off
  XINIT_NOTIFY[WEBHOOK]=off
  XINIT_NOTIFY[ERROR]=""
  XINIT_NOTIFY[WEBHOOK_ERROR]=""
  XINIT_NOTIFY[LAST_TIME]=0
  XINIT_NOTIFY[LAST_HELD]=0
  [ "${#XINIT_NOTIFY_RCPT[@]}" -eq 0 ] || mail=true
  [ -z "${XINIT_NOTIFY[HOOK_URL]-}" ] || hook=true
  [ "$mail" = true ] || [ "$hook" = true ] || return 0
  now="${XINIT_NOTIFY[NOW]-}"
  [ -n "$now" ] || now="$(xinit_now)" || return 1
  signature="${XINIT_NOTIFY[SIGNATURE]-${XINIT_NOTIFY[CHECKS]-}}"
  [ "${XINIT_NOTIFY[UNLIMITED]-}" != true ] || limited=false
  if [ "$limited" = true ] && xinit_notify_recent "$event" "$signature" "${XINIT_NOTIFY[REPEAT]}" "$now"; then
    xinit_notify_remember "$event" "$signature" "${XINIT_NOTIFY[LAST_TIME]}" \
      "$((XINIT_NOTIFY[LAST_HELD] + 1))" || true
    [ "$mail" = false ] || XINIT_NOTIFY[MAIL]=held
    [ "$hook" = false ] || XINIT_NOTIFY[WEBHOOK]=held
    return 0
  fi
  if [ "$mail" = true ]; then
    if _xinit_notify_send_mail "$event" "$message"; then
      XINIT_NOTIFY[MAIL]=sent
      sent=true
    else
      XINIT_NOTIFY[MAIL]=failed
      xinit_log_journal "mail not sent: ${XINIT_NOTIFY[ERROR]}"
      rc=1
    fi
  fi
  if [ "$hook" = true ]; then
    if _xinit_notify_send_webhook "$event" "$message"; then
      XINIT_NOTIFY[WEBHOOK]=sent
      sent=true
    else
      XINIT_NOTIFY[WEBHOOK]=failed
      xinit_log_journal "webhook not sent: ${XINIT_NOTIFY[WEBHOOK_ERROR]}"
      rc=1
    fi
  fi
  [ "$sent" = false ] || [ "$limited" = false ] ||
    xinit_notify_remember "$event" "$signature" "$now" 0 || true
  return "$rc"
}

# xinit_notify <event> <message>: notify, in the system log, by mail and to the webhook. Returns
# 1 when a mail or a request could not be sent, as xinit_notify_deliver.
xinit_notify() {
  xinit_notify_journal "$1" "$2"
  xinit_notify_deliver "$1" "$2"
}

# _xinit_notify_crash_report <cause> <now>: build the report of a crash, and set what the
# notification says of it: its summary, where it is, and the archive to attach. There is one per
# NOTIFY_REPEAT, whatever is sent: an XWiki that crashes again and again does not fill the disk.
# It holds no thread dump: the JVM that crashed is gone, and the one that starts has nothing to
# tell. A report that cannot be built stops nothing: the system log says why.
_xinit_notify_crash_report() {
  local cause="$1" now="$2" name names=() reason
  # Root builds none where it cannot remember that it did: in the state of another user.
  xinit_state_is_mine || return 0
  ! xinit_notify_recent crash-report "" "${XINIT_NOTIFY[REPEAT]}" "$now" || return 0
  for name in ${XINIT_CFG[CHECKS]//,/ }; do
    names+=("$name")
  done
  if ! xinit_report_config; then
    reason="${XINIT_REPORT[ERROR]}"
  elif ! xinit_checks_known "${names[@]}"; then
    reason="CHECKS: unknown check $XINIT_CHECK_UNKNOWN"
  else
    # What the checks see right after the crash goes in the report.
    xinit_checks_run "${names[@]}" || true
    XINIT_REPORT[CAUSE]="$cause"
    XINIT_REPORT[HOLD]=true
    XINIT_REPORT[NO_THREADS]="XWiki had crashed"
    if xinit_report_build; then
      xinit_log_journal "report stored in ${XINIT_REPORT[FILE]}"
      XINIT_NOTIFY[BODY]="$XINIT_REPORT_SUMMARY"
      XINIT_NOTIFY[REPORT]="${XINIT_REPORT[FILE]}"
      XINIT_NOTIFY[ATTACH]="${XINIT_REPORT[ARCHIVE]}"
      XINIT_NOTIFY[ATTACH_NAME]="${XINIT_REPORT[NAME]}.tar.gz"
      ! xinit_notify_oom || XINIT_NOTIFY[OOM]=true
      xinit_notify_remember crash-report "" "$now" 0 || true
      return 0
    fi
    reason="${XINIT_REPORT[ERROR]}"
  fi
  xinit_log_journal "no report: $reason"
}

# xinit_cmd_notify crash: the `xinit notify` command, which the unit of XWiki starts when it stops
# for another reason than being asked to. It notifies the crash, with a report of what is left.
xinit_cmd_notify() {
  local event="${1:-}" unit line detail="" source message now rc=0
  [ $# -eq 1 ] && [ "$event" = crash ] || xinit_die "usage: xinit notify crash" "$XINIT_EXIT_USAGE"
  xinit_notify_config || xinit_die "${XINIT_NOTIFY[ERROR]}"
  xinit_layout_resolve || true
  unit="${XINIT_LAYOUT[UNIT]-}"
  source="${XINIT_LAYOUT[LOG_SOURCE]-}"
  [ -n "$unit" ] || xinit_die "notify: no XWiki installation is known for the instance $XINIT_INSTANCE"
  now="$(xinit_now)"
  # What systemd said about it.
  if [[ "$source" == journal:* ]] && _xinit_journal -u "${source#journal:}" --since "-120s"; then
    while IFS= read -r line; do
      case "$line" in
        *"Main process exited"* | *"Failed with result"*) detail="${line#*: }" ;;
      esac
    done < <(printf '%s\n' "$XINIT_JOURNAL_OUTPUT")
  fi
  message="$unit stopped unexpectedly${detail:+: $detail}"
  xinit_notify_reset
  XINIT_NOTIFY[TITLE]="XWiki crashed"
  XINIT_NOTIFY[STATUS]=crit
  # The kernel killed it for memory: systemd names that result.
  [[ "$detail" != *oom-kill* ]] || XINIT_NOTIFY[OOM]=true
  # The report and the notification count from the same time: in a crash loop, the mail that
  # is sent is the one that has the report.
  XINIT_NOTIFY[NOW]="$now"
  # The line in the system log first: the report takes the time of the checks.
  xinit_notify_journal crash "$message"
  _xinit_notify_crash_report "$message" "$now"
  xinit_notify_deliver crash "$message" || rc="$XINIT_EXIT_UNKNOWN"
  xinit_report_release
  return "$rc"
}
