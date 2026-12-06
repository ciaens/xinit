#!/usr/bin/env bats
# Notifications: the line in the system log, the mail and the webhook. Scenarios S-NOTIFY-* of
# docs/TESTING.md, on fakes: curl is given each mail and each request to a webhook, and keeps it.

load helpers

setup() {
  use_fixture tomcat10-pgsql
  use_state
  DUMPS="$FIXTURES/journal/thread-dumps-unit.txt"
  STATE_DIR="$XINIT_STATE_DIR/default"
  TMPDIR="$BATS_TEST_TMPDIR/tmp"
  mkdir -p "$TMPDIR"
  # The name of the host, which bash keeps when it is given one.
  export TMPDIR FAKE_JOURNAL_UNIT="$DUMPS" HOSTNAME=wiki1.example.org
}

# watch_at <seconds after $NOW> [xinit watch arguments...]: one run at that time, in JSON.
watch_at() {
  local offset="$1"
  shift
  XINIT_TEST_NOW=$((NOW + offset)) run --separate-stderr "$XINIT" watch --format json "$@"
}

# notified: the event this run notified and what became of its mail, or nothing.
notified() { json "d['watch']['notification'] and d['watch']['notification']['event'] + ' ' + d['watch']['notification']['mail']"; }

# hooked: what became of the request to the webhook, for the event this run notified.
hooked() { json "d['watch']['notification']['webhook']"; }

# w <field>: a field of the "watch" member of the output.
w() { json "d['watch']['$1']"; }

# fields <event>: how many entries of the system log have this event.
fields() { calls logger | grep -cx "XINIT_EVENT=$1" || true; }

# libraries: source the libraries of xinit, as bin/xinit does, to call a function of theirs.
# xinit then sets a trap of its own in place of the one bats tells a failed test with: put that
# one back with `eval "$BATS_EXIT_TRAP"` once xinit was called.
libraries() {
  local lib
  BATS_EXIT_TRAP="$(trap -p EXIT)"
  for lib in core config parse result layout check state maint act checks/oom notify; do
    # shellcheck disable=SC1090  # the libraries, as bin/xinit sources them
    source "$XINIT_REPO/lib/xinit/$lib.sh"
  done
}

# failing: from now on, XWiki does not answer.
failing() { export FAKE_CURL_EXIT=28 FAKE_CURL_ERROR="Operation timed out"; }
healed() { unset FAKE_CURL_EXIT FAKE_CURL_ERROR; }

# no_name: from now on, the host name of the URL of XWiki does not resolve.
no_name() { export FAKE_CURL_EXIT=6 FAKE_CURL_ERROR="Could not resolve host: localhost"; }

@test "S-NOTIFY-01 notify: a restart is mailed once it is done, with the report" {
  failing
  conf <<<"RESTART_AFTER=1
MAIL=admin@example.org, ops@example.org"
  watch_at 0
  [ "$status" -eq 0 ]
  [ "$(w action)" = restart ]
  [ "$(w restart_ok)" = True ]
  [ "$(notified)" = "restart sent" ]
  [ "$(mails)" = 1 ]
  # Nothing but fixed options on the command line of curl: the rest is read from its input.
  [ "$(calls curl | grep -- '--config')" = "-q -sS --max-time 30 --config -" ]
  [ "$(mail_options 1)" = "url = \"smtp://localhost:25/wiki1.example.org\"
mail-from = \"xinit@wiki1.example.org\"
mail-rcpt = \"admin@example.org\"
mail-rcpt = \"ops@example.org\"
upload-file = \"$(sed -n 's/^upload-file = "\(.*\)"$/\1/p' "$FAKEBIN/mail-1.config")\"" ]
  [ "$(cat "$FAKEBIN/mail-1.mode")" = 600 ]
  [ "$(mail_header 1 Subject)" = "[xinit] default on wiki1.example.org: XWiki restarted (http)" ]
  [ "$(mail_header 1 From)" = "xinit <xinit@wiki1.example.org>" ]
  [ "$(mail 1 | sed -n '/^To:/,/^Subject:/p')" = "To: admin@example.org,
 ops@example.org
Subject: [xinit] default on wiki1.example.org: XWiki restarted (http)" ]
  [ "$(mail_header 1 Date)" = "Fri, 15 Jan 2027 08:00:00 +0000" ]
  [ "$(mail_header 1 Auto-Submitted)" = "auto-generated" ]
  # Every line ends with CR LF, and none is longer than a mail server takes.
  [ "$(grep -vc $'\r$' "$FAKEBIN/mail-1.eml")" = 0 ]
  [ "$(awk '{ if (length($0) > max) max = length($0) } END { print (max <= 901) }' "$FAKEBIN/mail-1.eml")" = 1 ]
  # What happened, how the restart went, and what the report says.
  mail 1 | grep -qx "http (timeout) failed in 1 runs in a row: restarting tomcat10.service"
  mail 1 | grep -qx "The restart was done."
  mail 1 | grep -qx "Instance: default"
  mail 1 | grep -qx "Report: $STATE_DIR/reports/report-20270115T080000Z.tar.gz (attached)"
  mail 1 | grep -q "^Thread dumps: 3 "
  # The attachment is the report.
  mail_attachment 1 "$BATS_TEST_TMPDIR/attached.tar.gz"
  cmp "$BATS_TEST_TMPDIR/attached.tar.gz" "$STATE_DIR/reports/report-20270115T080000Z.tar.gz"
  mail 1 | grep -qx 'Content-Disposition: attachment; filename="xinit-report-default-20270115T080000Z.tar.gz"'
  # The entry of the system log can be found by its fields.
  [ "$(fields restart)" = 1 ]
  calls logger | grep -qx "XINIT_INSTANCE=default"
  calls logger | grep -qx "XINIT_CHECK=http"
  calls logger | grep -qx "XINIT_STATUS=crit"
  calls logger | grep -qx "SYSLOG_IDENTIFIER=xinit"
  calls logger | grep -q "^MESSAGE=instance default: notification (restart): http (timeout) failed"
  # Nothing is left behind.
  [ -z "$(ls -A "$TMPDIR")" ]
}

@test "S-NOTIFY-01 notify: a restart that fails is mailed as such" {
  failing
  export FAKE_RESTART_ERROR="Access denied"
  conf <<<"RESTART_AFTER=1
MAIL=admin@example.org"
  watch_at 0
  [ "$status" -eq 3 ]
  [ "$(w restart_ok)" = False ]
  [ "$(notified)" = "restart sent" ]
  [ "$(mail_header 1 Subject)" = "[xinit] default on wiki1.example.org: the restart of XWiki failed (http)" ]
  mail 1 | grep -qx "The restart failed: systemctl failed with status 1: Access denied"
}

@test "S-NOTIFY-01 notify: without MAIL, a notification is a line in the system log" {
  failing
  conf <<<"RESTART_AFTER=1"
  watch_at 0
  [ "$(w action)" = restart ]
  [ "$(notified)" = "restart off" ]
  [ "$(mails)" = 0 ]
  [ "$(fields restart)" = 1 ]
  [ ! -e "$STATE_DIR/notify" ]
}

@test "S-NOTIFY-02 notify: the subject starts with [OOM] when the oom check found one" {
  export FAKE_JOURNAL_UNIT="$FIXTURES/journal/heap-oom-unit.txt"
  conf <<<"RESTART_AFTER=1
MAIL=admin@example.org"
  watch_at 0
  [ "$(w action)" = restart ]
  [ "$(w failed_checks)" = "['oom']" ]
  [ "$(mail_header 1 Subject)" = "[xinit] [OOM] default on wiki1.example.org: XWiki restarted (oom)" ]
}

@test "S-NOTIFY-03 notify: a restart is posted to the webhook, as JSON with what the mail says" {
  failing
  webhook_file "# the receiver of the operations team" \
    "https://hooks.example.org/xinit/T0p-S3cret?room=[ops]" 'X-Token: a "quoted" \ value'
  conf <<<"RESTART_AFTER=1"
  watch_at 0
  [ "$status" -eq 0 ]
  [ "$(w action)" = restart ]
  [ "$(w restart_ok)" = True ]
  [ "$(notified)" = "restart off" ]
  [ "$(hooked)" = sent ]
  [ "$(hooks)" = 1 ]
  [ "$(mails)" = 0 ]
  # Nothing but fixed options on the command line of curl: the URL is read from its input.
  [ "$(calls curl | grep -- '--config')" = "-q -sS --max-time 30 --config -" ]
  [ "$(hook_options 1)" = "url = \"https://hooks.example.org/xinit/T0p-S3cret?room=[ops]\"
globoff
proto = \"=http,https\"
header = \"Content-Type: application/json\"
header = \"X-Token: a \\\"quoted\\\" \\\\ value\"
data-binary = \"@$(sed -n 's/^data-binary = "@\(.*\)"$/\1/p' "$FAKEBIN/hook-1.config")\"
output = \"/dev/null\"
write-out = \"%{http_code}\"" ]
  [ "$(cat "$FAKEBIN/hook-1.mode")" = 600 ]
  [ "$(hook 1 'sorted(d)')" = "['checks', 'event', 'held', 'host', 'instance', 'message', 'oom', 'report', 'status', 'subject', 'summary', 'time', 'title']" ]
  [ "$(hook 1 'd["instance"], d["host"], d["event"], d["status"], d["oom"], d["held"]')" = "('default', 'wiki1.example.org', 'restart', 'crit', False, 0)" ]
  [ "$(hook 1 'd["checks"]')" = "['http']" ]
  [ "$(hook 1 'd["title"]')" = "XWiki restarted" ]
  [ "$(hook 1 'd["subject"]')" = "[xinit] default on wiki1.example.org: XWiki restarted (http)" ]
  [ "$(hook 1 'd["message"]')" = "http (timeout) failed in 1 runs in a row: restarting tomcat10.service
The restart was done." ]
  [ "$(hook 1 'd["time"]')" = "2027-01-15T08:00:00Z" ]
  [ "$(hook 1 'd["report"]')" = "$(w report)" ]
  [ "$(hook 1 '"Thread dumps: 3 " in d["summary"]')" = True ]
  # The URL is a secret: it is in no log, and in nothing xinit keeps or prints.
  run ! grep -rq "T0p-S3cret" "$FAKEBIN/logger.calls" "$XINIT_STATE_DIR"
  # shellcheck disable=SC2154  # $stderr is set by bats' run
  [[ "$output$stderr" != *"T0p-S3cret"* ]]
  # The entry of the system log is the same as without a webhook.
  [ "$(fields restart)" = 1 ]
  # Nothing is left behind.
  [ -z "$(ls -A "$TMPDIR")" ]
}

@test "S-NOTIFY-03 notify: for a chat, the text is short: what happened and the results of the checks" {
  failing
  webhook_file "https://hooks.example.org/services/T0p/S3cret"
  conf <<<"RESTART_AFTER=1
WEBHOOK_FORMAT=slack"
  watch_at 0
  [ "$(hooked)" = sent ]
  [ "$(hook 1 'sorted(d)')" = "['text']" ]
  [ "$(hook 1 'd["text"].split("\n")[0]')" = "[xinit] default on wiki1.example.org: XWiki restarted (http)" ]
  [ "$(hook 1 'd["text"].split("\n")[1:4]')" = "['\`\`\`', 'http (timeout) failed in 1 runs in a row: restarting tomcat10.service', 'The restart was done.']" ]
  [ "$(hook 1 'd["text"].split("\n")[-1]')" = '```' ]
  [ "$(hook 1 '[l for l in d["text"].split("\n") if l.startswith("crit ")][0].split()[:2]')" = "['crit', 'http']" ]
  [ "$(hook 1 '"Report: " + "'"$(w report)"'" in d["text"].split("\n")')" = True ]
  # The summary of the thread dumps is for the mail.
  [ "$(hook 1 '"Thread dumps" in d["text"]')" = False ]
}

@test "S-NOTIFY-03 notify: for Matrix, a PUT with a transaction of its own and the token in a header" {
  failing
  webhook_file "https://matrix.example.org/_matrix/client/v3/rooms/%21abc%3Aexample.org/send/m.room.message/" \
    "Authorization: Bearer syt_S3cretToken"
  conf <<<"RESTART_AFTER=1
COOLDOWN=0
MAX_RESTARTS=10
NOTIFY_REPEAT=0
WEBHOOK_FORMAT=matrix"
  watch_at 0
  watch_at 60
  [ "$(hooked)" = sent ]
  [ "$(hooks)" = 2 ]
  hook_options 1 | grep -qx 'request = "PUT"'
  hook_options 1 | grep -qxF 'header = "Authorization: Bearer syt_S3cretToken"'
  hook_options 1 | grep -qxE 'url = "https://matrix\.example\.org/_matrix/client/v3/rooms/%21abc%3Aexample\.org/send/m\.room\.message/xinit-1800000000-[0-9]+-[0-9]+"'
  # A transaction is sent once.
  [ "$(hook_options 1 | grep '^url')" != "$(hook_options 2 | grep '^url')" ]
  [ "$(hook 1 'sorted(d)')" = "['body', 'msgtype']" ]
  [ "$(hook 1 'd["msgtype"]')" = "m.text" ]
  [ "$(hook 1 'd["body"].split("\n")[:2]')" = "['[xinit] default on wiki1.example.org: XWiki restarted (http)', 'http (timeout) failed in 1 runs in a row: restarting tomcat10.service']" ]
  run ! grep -rq "S3cretToken" "$FAKEBIN/logger.calls" "$XINIT_STATE_DIR"
}

@test "S-NOTIFY-03 notify: NOTIFY_REPEAT counts for the mail and the webhook together" {
  failing
  webhook_file "https://hooks.example.org/xinit/T0p-S3cret"
  conf <<<"RESTART_AFTER=1
COOLDOWN=20min
MAX_RESTARTS=10
MAIL=admin@example.org"
  # The mail server is down: the webhook took it, and that counts.
  FAKE_SMTP_EXIT=7 watch_at 0
  [ "$(notified)" = "restart failed" ]
  [ "$(hooked)" = sent ]
  watch_at 1200
  [ "$(notified)" = "restart held" ]
  [ "$(hooked)" = held ]
  [ "$(hooks)" = 1 ]
  watch_at 3600
  [ "$(notified)" = "restart sent" ]
  [ "$(hooked)" = sent ]
  [ "$(hook 2 'd["held"]')" = 1 ]
  [ "$(mails)" = 2 ]
  # Neither took it: the next one is not held back.
  FAKE_SMTP_EXIT=7 FAKE_HOOK_EXIT=6 watch_at 7200
  [ "$(notified)" = "restart failed" ]
  [ "$(hooked)" = failed ]
  watch_at 8400
  [ "$(notified)" = "restart sent" ]
  [ "$(hooked)" = sent ]
}

@test "S-NOTIFY-03 notify: a webhook that fails does not stop the restart, and its URL is not logged" {
  failing
  webhook_file "https://hooks.example.org/xinit/T0p-S3cret"
  conf <<<"RESTART_AFTER=1
COOLDOWN=0
MAX_RESTARTS=10"
  FAKE_HOOK_EXIT=6 FAKE_HOOK_ERROR="Could not resolve host: hooks.example.org in https://hooks.example.org/xinit/T0p-S3cret" watch_at 0
  [ "$status" -eq 0 ]
  [ "$(w restart_ok)" = True ]
  [ "$(hooked)" = failed ]
  [[ "$(calls logger)" == *"instance default: webhook not sent: curl failed with status 6: Could not resolve host: hooks.example.org in (the URL)"* ]]
  run ! grep -q "T0p-S3cret" "$FAKEBIN/logger.calls"
  [ -z "$(ls -A "$TMPDIR")" ]
  # An answer that is not a success is a failure: an error, or a redirection, which is not followed.
  FAKE_HOOK_CODE=404 watch_at 60
  [ "$(hooked)" = failed ]
  [[ "$(calls logger)" == *"webhook not sent: the server answered 404"* ]]
  FAKE_HOOK_CODE=302 watch_at 120
  [ "$(hooked)" = failed ]
  FAKE_HOOK_CODE=204 watch_at 180
  [ "$(hooked)" = sent ]
}

@test "S-NOTIFY-03 notify: a crash and a maintenance that lasts are posted too" {
  webhook_file "https://hooks.example.org/xinit/T0p-S3cret"
  printf '%s\n' "tomcat10.service: Failed with result 'oom-kill'." >"$BATS_TEST_TMPDIR/journal"
  FAKE_JOURNAL_UNIT="$BATS_TEST_TMPDIR/journal" run "$XINIT" notify crash
  [ "$status" -eq 0 ]
  [ "$(hook 1 'd["event"], d["oom"], d["status"], d["checks"]')" = "('crash', True, 'crit', [])" ]
  # With where the report of the crash is, and its summary.
  [ "$(hook 1 'd["report"]')" = "$STATE_DIR/reports/report-20270115T080000Z.tar.gz" ]
  [ "$(hook 1 'd["summary"].splitlines()[4]')" = "Cause: tomcat10.service stopped unexpectedly: Failed with result 'oom-kill'." ]
  FAKE_JOURNAL_UNIT="$BATS_TEST_TMPDIR/journal" run "$XINIT" notify crash
  [ "$(hooks)" = 1 ]
  FAKE_HOOK_CODE=500 XINIT_TEST_NOW=$((NOW + 3600)) run "$XINIT" notify crash
  [ "$status" -eq 3 ]
  run "$XINIT" maint on --for 4h
  watch_at 7200
  [ "$(notified)" = "maintenance off" ]
  [ "$(hooked)" = sent ]
  [ "$(hook 3 'd["event"], d["title"], d["status"]')" = "('maintenance', 'still in maintenance', None)" ]
}

@test "S-NOTIFY-03 report: --send posts to the webhook, with or without MAIL" {
  webhook_file "https://hooks.example.org/xinit/T0p-S3cret"
  run --separate-stderr "$XINIT" report --send --format json
  [ "$status" -eq 0 ]
  [ "$(json 'd["mail"], d["webhook"]')" = "('off', 'sent')" ]
  [ "$(hook 1 'd["event"], d["report"]')" = "('report', '$(json 'd["report"]')')" ]
  # Each time: someone asks.
  run --separate-stderr "$XINIT" -o MAIL=admin@example.org report --send --format json
  [ "$(json 'd["mail"], d["webhook"]')" = "('sent', 'sent')" ]
  [ "$(hooks)" = 2 ]
  FAKE_HOOK_CODE=403 run --separate-stderr "$XINIT" report --send --format json
  [ "$status" -eq 3 ]
  [ "$(json 'd["webhook"]')" = failed ]
  [ -f "$(json 'd["report"]')" ]
  # Without --send, nothing is posted.
  run --separate-stderr "$XINIT" report --format json
  [ "$(json 'd["mail"], d["webhook"]')" = "(None, None)" ]
  [ "$(hooks)" = 3 ]
}

@test "S-NOTIFY-03 notify: what a chat reads as markup, and what is not text, does not reach it" {
  local long
  libraries
  webhook_file "https://hooks.example.org/services/T0p/S3cret"
  # shellcheck disable=SC2034  # read by the libraries
  XINIT_INSTANCE=default
  # shellcheck disable=SC2034  # read by the libraries
  XINIT_CFG[WEBHOOK_FORMAT]=slack XINIT_CFG[STATE_DIR]="$XINIT_STATE_DIR"
  xinit_notify_config
  long="$(printf 'x%.0s' {1..5000})"
  xinit_notify_reset
  XINIT_NOTIFY[TITLE]="a title"
  xinit_notify_deliver restart $'a <!channel> & <https://example.org|link> ```\n@here \033[31m\001 caf\xc3\xa9 \xff\xfe\n'"$long"
  eval "$BATS_EXIT_TRAP"
  [ "${XINIT_NOTIFY[WEBHOOK]}" = sent ]
  [ "$(hook 1 'd["text"].split("\n")[2]')" = "a &lt;!channel&gt; &amp; &lt;https://example.org|link&gt; '''" ]
  # What is left of the text is in a block that a chat shows as it is.
  [ "$(hook 1 'd["text"].count(chr(96) * 3)')" = 2 ]
  [ "$(hook 1 'd["text"].split("\n")[3] == "@here  [31m  caf\u00e9 "')" = True ]
  # Cut, and said so.
  [ "$(hook 1 'len(d["text"]) < 3100')" = True ]
  [ "$(hook 1 'd["text"].split("\n")[-2]')" = "[cut]" ]
  [ "$(LC_ALL=C grep -c $'[\001-\011\013-\037]' "$FAKEBIN/hook-1.json")" = 0 ]
}

@test "S-NOTIFY-03 notify: a wrong webhook stops watch before it does anything, without showing the URL" {
  local bad
  failing
  conf <<<"RESTART_AFTER=1"
  for bad in "ftp://hooks.example.org/T0p-S3cret" "hooks.example.org/T0p-S3cret" \
    "https://hooks.example.org/T0p S3cret" 'https://hooks.example.org/T0p-S3cret"' \
    'https://hooks.example.org/T0p-S3cret\' "https://hooks.example.org/{T0p-S3cret}"; do
    webhook_file "$bad"
    watch_at 0
    [ "$status" -eq 3 ] || { echo "accepted: $bad"; false; }
    [ -z "$output" ]
    # shellcheck disable=SC2154  # $stderr is set by bats' run
    [[ "$stderr" != *"S3cret"* ]]
  done
  # A header is "Name: value", and nothing that curl would read from a file.
  for bad in "@/etc/passwd" "X-Token" "X Token: 1" ": 1" $'X-Token: a\tb'; do
    webhook_file "https://hooks.example.org/T0p-S3cret" "$bad"
    watch_at 0
    [ "$status" -eq 3 ] || { echo "accepted: $bad"; false; }
  done
  # A file with no URL.
  webhook_file "# later"
  watch_at 0
  [ "$status" -eq 3 ]
  # A URL of Matrix ends where the transaction goes.
  webhook_file "https://matrix.example.org/_matrix/client/v3/rooms/%21abc/send/m.room.message?access_token=S3cret"
  XINIT_WEBHOOK_FORMAT=matrix watch_at 0
  [ "$status" -eq 3 ]
  [[ "$stderr" != *"S3cret"* ]]
  webhook_file "https://hooks.example.org/T0p-S3cret"
  for bad in "WEBHOOK_FORMAT=teams" "WEBHOOK_CREDENTIALS=relative" \
    "WEBHOOK_CREDENTIALS=$BATS_TEST_TMPDIR/missing"; do
    conf <<<"RESTART_AFTER=1
$bad"
    watch_at 0
    [ "$status" -eq 3 ] || { echo "accepted: $bad"; false; }
  done
  [ "$(hooks)" = 0 ]
  [ -z "$(calls systemctl | grep '^restart ' || true)" ]
  [ ! -e "$STATE_DIR/state" ]
  # A file named in the configuration, and no file: no webhook.
  cp "$XINIT_CONF_DIR/credentials/webhook" "$BATS_TEST_TMPDIR/my hook"
  rm "$XINIT_CONF_DIR/credentials/webhook"
  conf <<<"RESTART_AFTER=1
COOLDOWN=0"
  watch_at 0
  [ "$(hooked)" = off ]
  XINIT_WEBHOOK_CREDENTIALS="$BATS_TEST_TMPDIR/my hook" watch_at 60
  [ "$(hooked)" = sent ]
}

@test "S-NOTIFY-04 notify: the same notification is not mailed again within NOTIFY_REPEAT" {
  failing
  conf <<<"RESTART_AFTER=1
COOLDOWN=20min
MAX_RESTARTS=10
MAIL=admin@example.org"
  watch_at 0
  [ "$(notified)" = "restart sent" ]
  [ "$(stat -c %a "$STATE_DIR/notify")" = 600 ]
  watch_at 1200
  [ "$(w action)" = restart ]
  [ "$(notified)" = "restart held" ]
  watch_at 2400
  [ "$(notified)" = "restart held" ]
  [ "$(mails)" = 1 ]
  # An hour after the mail, the next one leaves, and says what was held back.
  watch_at 3600
  [ "$(notified)" = "restart sent" ]
  [ "$(mails)" = 2 ]
  mail 2 | grep -qx "Not mailed since 2027-01-15 08:00:00 UTC: 2 notifications like this one."
  run ! grep -q "Not mailed since" "$FAKEBIN/mail-1.eml"
  # The system log has them all.
  [ "$(fields restart)" = 4 ]
}

@test "S-NOTIFY-04 notify: with NOTIFY_REPEAT=0 each one is mailed" {
  failing
  conf <<<"RESTART_AFTER=1
COOLDOWN=20min
NOTIFY_REPEAT=0
MAIL=admin@example.org"
  watch_at 0
  watch_at 1200
  [ "$(notified)" = "restart sent" ]
  [ "$(mails)" = 2 ]
}

@test "S-NOTIFY-04 notify: another event is mailed within NOTIFY_REPEAT" {
  failing
  conf <<<"RESTART_AFTER=1
COOLDOWN=0
MAX_RESTARTS=1
MAIL=admin@example.org"
  watch_at 0
  [ "$(notified)" = "restart sent" ]
  watch_at 60
  [ "$(w reason)" = flapping ]
  [ "$(notified)" = "flapping sent" ]
  [ "$(mail_header 2 Subject)" = "[xinit] default on wiki1.example.org: XWiki still fails after restarts (http)" ]
  # It comes with a report too.
  mail 2 | grep -q "^Report: .*report-20270115T080100Z.tar.gz (attached)$"
  watch_at 120
  [ -z "$(notified)" ]
  [ "$(mails)" = 2 ]
}

@test "S-NOTIFY-05 notify: a mail that cannot be sent does not stop the restart, and is tried again" {
  failing
  export FAKE_SMTP_EXIT=7 FAKE_SMTP_ERROR="Failed to connect to localhost port 25"
  conf <<<"RESTART_AFTER=1
COOLDOWN=20min
MAIL=admin@example.org"
  watch_at 0
  [ "$status" -eq 0 ]
  [ "$(w restart_ok)" = True ]
  [ "$(notified)" = "restart failed" ]
  [[ "$(calls logger)" == *"instance default: mail not sent: curl failed with status 7: Failed to connect to localhost port 25"* ]]
  [ -z "$(ls -A "$TMPDIR")" ]
  # Not counted as mailed: the next one is not held back.
  unset FAKE_SMTP_EXIT
  watch_at 1200
  [ "$(notified)" = "restart sent" ]
}

@test "S-NOTIFY-06 notify: a maintenance that lasts is reminded, after MAINT_REMINDER_AFTER" {
  conf <<<"MAIL=admin@example.org"
  run "$XINIT" maint on --for 4h --reason "upgrade to 18.9"
  [ "$status" -eq 0 ]
  watch_at 0
  [ -z "$(notified)" ]
  # Not in its first two hours, the default length of a maintenance.
  watch_at 3600
  [ -z "$(notified)" ]
  watch_at 7140
  [ -z "$(notified)" ]
  watch_at 7200
  [ "$status" -eq 0 ]
  [ "$(notified)" = "maintenance sent" ]
  [ "$(mail_header 1 Subject)" = "[xinit] default on wiki1.example.org: still in maintenance" ]
  mail 1 | grep -qx "In maintenance for 2h, set by root (upgrade to 18.9): xinit does not restart XWiki. It ends in 2h, or with 'xinit maint off'."
  [ "$(mail_header 1 Content-Type)" = "text/plain; charset=UTF-8" ]
  # Then every MAINT_REMINDER.
  watch_at 7260
  [ -z "$(notified)" ]
  watch_at 10740
  [ -z "$(notified)" ]
  watch_at 10800
  [ "$(notified)" = "maintenance sent" ]
  [ "$(mails)" = 2 ]
  [ "$(fields maintenance)" = 2 ]
  # Not after its end.
  watch_at 14400
  [ -z "$(notified)" ]
}

@test "S-NOTIFY-06 notify: the first reminder waits for MAINT_REMINDER_AFTER, the next ones for MAINT_REMINDER" {
  conf <<<"MAINT_REMINDER_AFTER=30min
MAINT_REMINDER=10min"
  run "$XINIT" maint on --for 1d
  watch_at 1740
  [ -z "$(notified)" ]
  watch_at 1800
  [ "$(notified)" = "maintenance off" ]
  watch_at 2340
  [ -z "$(notified)" ]
  watch_at 2400
  [ "$(notified)" = "maintenance off" ]
  [ "$(fields maintenance)" = 2 ]
  # A new maintenance starts again from nothing.
  XINIT_TEST_NOW=$((NOW + 2460)) run "$XINIT" maint on --for 1d
  watch_at 2520
  [ -z "$(notified)" ]
}

@test "S-NOTIFY-06 notify: MAINT_REMINDER=0 reminds of nothing, and a mail that fails is not sent each minute" {
  conf <<<"MAINT_REMINDER=0
MAIL=admin@example.org"
  run "$XINIT" maint on --for 1d
  watch_at 7200
  [ -z "$(notified)" ]
  conf <<<"MAIL=admin@example.org"
  export FAKE_SMTP_EXIT=7
  watch_at 7260
  [ "$status" -eq 0 ]
  [ "$(notified)" = "maintenance failed" ]
  watch_at 7320
  [ -z "$(notified)" ]
  [ "$(mails)" = 1 ]
}

@test "S-NOTIFY-07 notify: checks that cannot tell any more are notified once, without a restart" {
  no_name
  conf <<<"MAIL=admin@example.org"
  watch_at 0
  [ "$(w reason)" = unknown ]
  [ -z "$(notified)" ]
  watch_at 60
  [ -z "$(notified)" ]
  watch_at 120
  [ "$status" -eq 0 ]
  [ "$(w action)" = none ]
  [ "$(w reason)" = cannot-check ]
  [ "$(notified)" = "cannot-check sent" ]
  [ "$(mail_header 1 Subject)" = "[xinit] default on wiki1.example.org: cannot check XWiki (http)" ]
  mail 1 | grep -qx "http (dns) could not tell in 3 runs in a row: XWiki is not watched, and nothing is done"
  # What the resolver of the host says is in the mail, and in the report.
  mail 1 | grep -qx "Name resolution:"
  mail 1 | grep -qxF '$ getent ahosts localhost'
  tar -tzf "$(w report)" | grep -q "/dns.txt$"
  calls logger | grep -qx "XINIT_STATUS=unknown"
  # Once: not at each run that follows.
  watch_at 180
  [ "$(w reason)" = cannot-check ]
  [ -z "$(notified)" ]
  [ "$(mails)" = 1 ]
  [ "$(calls systemctl | grep -c '^restart ' || true)" = 0 ]
  # Again after XWiki was seen healthy, when the last mail is old enough.
  healed
  watch_at 240
  [ "$(w reason)" = healthy ]
  no_name
  watch_at 7200
  watch_at 7260
  watch_at 7320
  [ "$(notified)" = "cannot-check sent" ]
}

@test "S-NOTIFY-07 notify: during a maintenance, checks that cannot tell are not notified" {
  no_name
  conf <<<"RESTART_AFTER=1
MAINT_REMINDER=0"
  run "$XINIT" maint on --for 10min
  watch_at 0
  [ "$(w reason)" = cannot-check ]
  [ -z "$(notified)" ]
  watch_at 600
  [ "$(notified)" = "cannot-check off" ]
}

@test "S-NOTIFY-08 report: --send mails the report to MAIL, each time" {
  conf <<<"MAIL=admin@example.org"
  run --separate-stderr "$XINIT" report --send --format json
  [ "$status" -eq 0 ]
  [ "$(json 'd["mail"]')" = sent ]
  [ "$(mail_header 1 Subject)" = "[xinit] default on wiki1.example.org: report" ]
  mail 1 | grep -qx "Report asked by root."
  mail_attachment 1 "$BATS_TEST_TMPDIR/attached.tar.gz"
  cmp "$BATS_TEST_TMPDIR/attached.tar.gz" "$(json 'd["report"]')"
  [ "$(fields report)" = 1 ]
  # Someone asks: it is not held back.
  run --separate-stderr "$XINIT" report --send --format json
  [ "$(json 'd["mail"]')" = sent ]
  [ "$(mails)" = 2 ]
  [ -z "$(ls -A "$TMPDIR")" ]
  # Without --send, nothing is mailed.
  run --separate-stderr "$XINIT" report --format json
  [ -z "$(json 'd["mail"]')" ]
  [ "$(mails)" = 2 ]
}

@test "S-NOTIFY-08 report: --send needs MAIL, which -o can give for one run" {
  run --separate-stderr "$XINIT" report --send
  [ "$status" -eq 3 ]
  # shellcheck disable=SC2154  # $stderr is set by bats' run
  [[ "$stderr" == *"--send needs MAIL"* ]]
  [ -z "$(calls kill)" ]
  run --separate-stderr "$XINIT" -o MAIL=someone@example.org report --send --format json
  [ "$status" -eq 0 ]
  [ "$(mail_options 1 | grep mail-rcpt)" = 'mail-rcpt = "someone@example.org"' ]
}

@test "S-NOTIFY-08 report: a report that cannot be mailed is still stored, and the exit code is 3" {
  export FAKE_SMTP_EXIT=67 FAKE_SMTP_ERROR="Login denied"
  conf <<<"MAIL=admin@example.org"
  run --separate-stderr "$XINIT" report --send --format json
  [ "$status" -eq 3 ]
  [ "$(json 'd["mail"]')" = failed ]
  [ -f "$(json 'd["report"]')" ]
  [ -z "$(ls -A "$TMPDIR")" ]
}

@test "S-NOTIFY-08 report: root mails what it built, when the state belongs to another user" {
  mkdir -p "$XINIT_STATE_DIR"
  export FAKE_STATE_OWNER=990:985
  fake setsid '[ "$1" = --wait ] && shift; exec "$@"'
  fake setpriv "cat >'$FAKEBIN/stored.tar.gz'; echo /somewhere/report-1.tar.gz"
  conf <<<"MAIL=admin@example.org"
  run --separate-stderr "$XINIT" report --send --format json
  [ "$status" -eq 0 ]
  [ "$(json 'd["mail"]')" = sent ]
  mail_attachment 1 "$BATS_TEST_TMPDIR/attached.tar.gz"
  cmp "$BATS_TEST_TMPDIR/attached.tar.gz" "$FAKEBIN/stored.tar.gz"
  # Root wrote nothing in the directory of that user.
  [ -z "$(ls -A "$XINIT_STATE_DIR")" ]
  [ -z "$(ls -A "$TMPDIR")" ]
}

@test "S-NOTIFY-08 notify: a report over MAIL_ATTACH_MAX is not attached, and the mail says so" {
  conf <<<"MAIL=admin@example.org
MAIL_ATTACH_MAX=0"
  run --separate-stderr "$XINIT" report --send --format json
  [ "$status" -eq 0 ]
  [ "$(mail_header 1 Content-Type)" = "text/plain; charset=UTF-8" ]
  mail 1 | grep -q "^Report: .*report-20270115T080000Z.tar.gz (not attached: [0-9]* kB is more than MAIL_ATTACH_MAX)$"
  run ! grep -q "Content-Disposition" "$FAKEBIN/mail-1.eml"
}

@test "S-NOTIFY-09 notify: a crash is mailed, with [OOM] when the kernel killed XWiki for memory" {
  conf <<<"MAIL=admin@example.org"
  printf '%s\n' "tomcat10.service: A process of this unit has been killed by the OOM killer." \
    "tomcat10.service: Failed with result 'oom-kill'." >"$BATS_TEST_TMPDIR/journal"
  FAKE_JOURNAL_UNIT="$BATS_TEST_TMPDIR/journal" run "$XINIT" notify crash
  [ "$status" -eq 0 ]
  [ "$(mail_header 1 Subject)" = "[xinit] [OOM] default on wiki1.example.org: XWiki crashed" ]
  mail 1 | grep -qx "tomcat10.service stopped unexpectedly: Failed with result 'oom-kill'."
  [ "$(fields crash)" = 1 ]
  # A crash loop does not fill a mailbox.
  FAKE_JOURNAL_UNIT="$BATS_TEST_TMPDIR/journal" run "$XINIT" notify crash
  [ "$status" -eq 0 ]
  [ "$(mails)" = 1 ]
  [ "$(fields crash)" = 2 ]
  # Another crash is not the kernel's doing.
  printf '%s\n' "tomcat10.service: Failed with result 'signal'." >"$BATS_TEST_TMPDIR/journal"
  FAKE_JOURNAL_UNIT="$BATS_TEST_TMPDIR/journal" XINIT_TEST_NOW=$((NOW + 3600)) run "$XINIT" notify crash
  [ "$(mail_header 2 Subject)" = "[xinit] default on wiki1.example.org: XWiki crashed" ]
}

@test "S-NOTIFY-09 notify: a crash is mailed with a report of what is left, without thread dumps" {
  local report="$STATE_DIR/reports/report-20270115T080000Z.tar.gz"
  conf <<<"MAIL=admin@example.org"
  printf '%s\n' "tomcat10.service: Main process exited, code=killed, status=9/KILL" \
    "tomcat10.service: Failed with result 'signal'." >"$BATS_TEST_TMPDIR/journal"
  FAKE_JOURNAL_UNIT="$BATS_TEST_TMPDIR/journal" run "$XINIT" notify crash
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$report")" = 600 ]
  mail 1 | grep -qxF "Report: $report (attached)"
  mail_attachment 1 "$BATS_TEST_TMPDIR/attached.tar.gz"
  cmp "$report" "$BATS_TEST_TMPDIR/attached.tar.gz"
  # The JVM that crashed is gone, and the one that starts has nothing to tell: none is asked.
  tar -tzf "$report" >"$BATS_TEST_TMPDIR/list"
  grep -q "/summary.txt$" "$BATS_TEST_TMPDIR/list"
  grep -q "/journal.txt$" "$BATS_TEST_TMPDIR/list"
  run ! grep -q "/threads" "$BATS_TEST_TMPDIR/list"
  [ -z "$(calls kill)" ]
  [ -z "$(calls sleep)" ]
  tar -xzOf "$report" --wildcards '*/summary.txt' |
    grep -qxF "Cause: tomcat10.service stopped unexpectedly: Failed with result 'signal'."
  tar -xzOf "$report" --wildcards '*/journal.txt' | grep -q "Main process exited, code=killed"
}

@test "S-NOTIFY-09 notify: an XWiki that crashes again and again gives one report per NOTIFY_REPEAT" {
  reports() { find "$STATE_DIR/reports" -name 'report-*.tar.gz' | wc -l; }
  # Also when nothing is sent: the report is what tells of the crash later.
  run "$XINIT" notify crash
  [ "$status" -eq 0 ]
  [ "$(reports)" = 1 ]
  [ "$(calls logger | grep -cF -- "-- instance default: report stored in $STATE_DIR/reports/")" = 1 ]
  XINIT_TEST_NOW=$((NOW + 60)) run "$XINIT" notify crash
  [ "$status" -eq 0 ]
  XINIT_TEST_NOW=$((NOW + 3599)) run "$XINIT" notify crash
  [ "$(reports)" = 1 ]
  [ "$(fields crash)" = 3 ]
  XINIT_TEST_NOW=$((NOW + 3600)) run "$XINIT" notify crash
  [ "$(reports)" = 2 ]
  conf <<<"NOTIFY_REPEAT=0"
  XINIT_TEST_NOW=$((NOW + 3601)) run "$XINIT" notify crash
  [ "$(reports)" = 3 ]
}

@test "notify: the report of a crash and its mail are remembered at the same time" {
  # Else, in a crash loop, the mail that is sent an hour later is not the one with the report.
  conf <<<"MAIL=admin@example.org"
  run "$XINIT" notify crash
  [ "$status" -eq 0 ]
  [ "$(sed -n 's/^SENT_CRASH=\([0-9]*\) .*/\1/p' "$STATE_DIR/notify")" = "$NOW" ]
  [ "$(sed -n 's/^SENT_CRASH_REPORT=\([0-9]*\) .*/\1/p' "$STATE_DIR/notify")" = "$NOW" ]
  libraries
  # shellcheck disable=SC2034  # read by the libraries
  XINIT_INSTANCE=default
  # shellcheck disable=SC2034  # read by the libraries
  XINIT_CFG[MAIL]="admin@example.org" XINIT_CFG[STATE_DIR]="$XINIT_STATE_DIR"
  xinit_notify_config
  xinit_notify_reset
  XINIT_NOTIFY[NOW]=$((NOW + 4000))
  XINIT_TEST_NOW=$((NOW + 4060)) xinit_notify_deliver crash "again"
  eval "$BATS_EXIT_TRAP"
  [ "${XINIT_NOTIFY[MAIL]}" = sent ]
  [ "$(sed -n 's/^SENT_CRASH=\([0-9]*\) .*/\1/p' "$STATE_DIR/notify")" = "$((NOW + 4000))" ]
}

@test "notify: a crash whose report cannot be built is notified all the same" {
  conf <<<"MAIL=admin@example.org
REPORT_KEEP=0"
  run "$XINIT" notify crash
  [ "$status" -eq 0 ]
  [ "$(mails)" = 1 ]
  [ "$(mail_header 1 Subject)" = "[xinit] default on wiki1.example.org: XWiki crashed" ]
  run ! grep -q "Content-Disposition" "$FAKEBIN/mail-1.eml"
  [ ! -e "$STATE_DIR/reports" ]
  [ "$(calls logger | grep -cF -- "-- instance default: no report: REPORT_KEEP ")" = 1 ]
}

@test "S-NOTIFY-09 notify: a crash that cannot be mailed exits 3, with its line in the system log" {
  conf <<<"MAIL=admin@example.org"
  FAKE_SMTP_EXIT=7 run "$XINIT" notify crash
  [ "$status" -eq 3 ]
  [ "$(fields crash)" = 1 ]
}

@test "notify: root remembers nothing in a state that belongs to another user" {
  mkdir -p "$XINIT_STATE_DIR"
  export FAKE_STATE_OWNER=990:985
  conf <<<"MAIL=admin@example.org"
  run "$XINIT" notify crash
  [ "$status" -eq 0 ]
  run "$XINIT" notify crash
  [ "$(mails)" = 2 ]
  # Nor does it build a report at each crash, for another user to store.
  run ! grep -q "Content-Disposition" "$FAKEBIN/mail-2.eml"
  [ -z "$(ls -A "$XINIT_STATE_DIR")" ]
}

@test "notify: with a credentials file curl logs in, and only over TLS" {
  failing
  mkdir -p "$XINIT_CONF_DIR/credentials"
  echo "machine mail.example.org login xinit password Sm7pSecret99" >"$XINIT_CONF_DIR/credentials/smtp.netrc"
  conf <<<"RESTART_AFTER=1
COOLDOWN=0
MAX_RESTARTS=10
NOTIFY_REPEAT=0
MAIL=admin@example.org
MAIL_SMTP_URL=smtp://mail.example.org:587"
  watch_at 0
  [ "$(notified)" = "restart sent" ]
  mail_options 1 | grep -qxF 'url = "smtp://mail.example.org:587/wiki1.example.org"'
  mail_options 1 | grep -qxF "netrc-file = \"$XINIT_CONF_DIR/credentials/smtp.netrc\""
  mail_options 1 | grep -qx "ssl-reqd"
  # The password stays in its file.
  run ! grep -rq "Sm7pSecret99" "$FAKEBIN" "$XINIT_STATE_DIR"
  # MAIL_SMTP_TLS=no: the administrator takes it on.
  XINIT_MAIL_SMTP_TLS=no watch_at 60
  mail_options 2 | grep -q "^netrc-file = "
  run ! grep -qx "ssl-reqd" "$FAKEBIN/mail-2.config"
  # MAIL_SMTP_TLS=yes: also without a login.
  rm "$XINIT_CONF_DIR/credentials/smtp.netrc"
  watch_at 120
  run ! grep -q "netrc-file\|ssl-reqd" "$FAKEBIN/mail-3.config"
  XINIT_MAIL_SMTP_TLS=yes watch_at 180
  mail_options 4 | grep -qx "ssl-reqd"
  # A file named in the configuration.
  echo "machine mail.example.org login xinit password Sm7pSecret99" >"$BATS_TEST_TMPDIR/my netrc"
  XINIT_MAIL_SMTP_NETRC="$BATS_TEST_TMPDIR/my netrc" XINIT_MAIL_SMTP_URL=smtps://mail.example.org watch_at 240
  mail_options 5 | grep -qxF 'url = "smtps://mail.example.org/wiki1.example.org"'
  mail_options 5 | grep -qxF "netrc-file = \"$BATS_TEST_TMPDIR/my netrc\""
}

@test "notify: a wrong value of the configuration stops watch before it does anything" {
  local bad
  failing
  for bad in "MAIL=admin@example.org;id" "MAIL=*" "MAIL=<admin@example.org>" 'MAIL=a"b@example.org' \
    "MAIL_SMTP_URL=http://localhost" "MAIL_SMTP_URL=smtp://user:secret@localhost" \
    "MAIL_SMTP_URL=smtp://localhost/x y" "MAIL_FROM=xinit" "MAIL_SMTP_TLS=maybe" \
    "MAIL_ATTACH_MAX=5M" "MAIL_SMTP_NETRC=$BATS_TEST_TMPDIR/missing" "MAIL_SMTP_NETRC=relative" \
    "NOTIFY_REPEAT=often"; do
    conf <<<"RESTART_AFTER=1
MAIL=admin@example.org
$bad"
    watch_at 0
    [ "$status" -eq 3 ] || { echo "accepted: $bad"; false; }
    [ -z "$output" ]
  done
  [ "$(mails)" = 0 ]
  [ -z "$(calls systemctl | grep '^restart ' || true)" ]
  [ ! -e "$STATE_DIR/state" ]
  # Without MAIL, what only a mail needs is not looked at.
  conf <<<"MAIL_FROM=xinit"
  watch_at 0
  [ "$status" -eq 0 ]
  conf <<<"MAINT_REMINDER=sometimes"
  watch_at 0
  [ "$status" -eq 3 ]
}

@test "notify: what is not plain text reaches neither a header nor a long line" {
  local long
  libraries
  # shellcheck disable=SC2034  # read by the libraries
  XINIT_INSTANCE=default
  # shellcheck disable=SC2034  # read by the libraries
  XINIT_CFG[MAIL]="admin@example.org" XINIT_CFG[STATE_DIR]="$XINIT_STATE_DIR"
  xinit_notify_config
  long="$(printf 'x%.0s' {1..3000})"
  xinit_notify_reset
  XINIT_NOTIFY[TITLE]=$'a title\r\nBcc: thief@example.org'
  XINIT_NOTIFY[CHECKS]=$'http\r\nBcc:' XINIT_NOTIFY[BODY]="$long"$'\n.\nsecond \033[31m line\r'
  xinit_notify_deliver restart $'a message\r\nBcc: thief@example.org'
  eval "$BATS_EXIT_TRAP"
  [ "${XINIT_NOTIFY[MAIL]}" = sent ]
  # One Subject line, and no header a remote user could have added.
  [ "$(mail 1 | sed -n '1,/^$/p' | grep -c '^Bcc')" = 0 ]
  [ "$(mail_header 1 Subject)" = "[xinit] default on wiki1.example.org: a title??Bcc: thief@example.org (http??Bcc:)" ]
  [ "$(LC_ALL=C grep -c $'[\001-\010\013\014\016-\037]' "$FAKEBIN/mail-1.eml")" = 0 ]
  [ "$(awk '{ if (length($0) > max) max = length($0) } END { print max }' "$FAKEBIN/mail-1.eml")" = 901 ]
  # A line that is a dot alone would end the mail: it is sent as a line of the text, with its CR LF.
  [ "$(grep -c $'^\\.\r$' "$FAKEBIN/mail-1.eml")" = 1 ]
}
