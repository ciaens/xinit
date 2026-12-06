# shellcheck shell=bash
# Helpers for the integration tests: run commands in the test container, query XWiki, and inject
# or heal faults. Loaded by every tests/integration/*.bats file (`load helpers`).
#
# The container comes from tests/env/xwiki-env.sh; tests/run.sh starts it and exports:
#   XT_CONTAINER   container name
#   XT_VARIANT     image variant (tomcat10-pgsql, xjetty-mariadb...)

# For run --separate-stderr. One test sources this file from a plain bash, without bats.
if declare -F bats_require_minimum_version >/dev/null; then
  bats_require_minimum_version 1.5.0
fi

: "${XT_CONTAINER:?XT_CONTAINER is not set - run the tests through tests/run.sh}"
: "${XT_VARIANT:?XT_VARIANT is not set - run the tests through tests/run.sh}"

# The instance description written by tests/env/provision.sh (images built before it existed fall
# back to guessing from the variant name).
_xt_env="$(docker exec "$XT_CONTAINER" cat /etc/xinit-test-env 2>/dev/null || true)"
_xt_get() { sed -n "s/^$1=//p" <<<"$_xt_env"; }
XT_BASE_URL="$(_xt_get BASE_URL)"
XT_UNIT="$(_xt_get UNIT)"
XT_DB_UNIT="$(_xt_get DB_UNIT)"
XT_CONFIG_DIR="$(_xt_get CONFIG_DIR)"
: "${XT_BASE_URL:=http://localhost:8080/xwiki}"
if [ -z "$XT_UNIT" ]; then
  case "$XT_VARIANT" in
    xjetty-*) XT_UNIT=xwiki.service ;;
    *) XT_UNIT="$(sed -E 's/^(war-)?(tomcat[0-9]+)-.*/\2/' <<<"$XT_VARIANT").service" ;;
  esac
fi
if [ -z "$XT_DB_UNIT" ]; then
  case "$XT_VARIANT" in
    *-pgsql|*-pgsql-*) XT_DB_UNIT=postgresql.service ;;
    *) XT_DB_UNIT=mariadb.service ;;
  esac
fi
if [ -z "$XT_CONFIG_DIR" ]; then
  case "$XT_VARIANT" in
    war-*) XT_CONFIG_DIR="/var/lib/${XT_UNIT%.service}/webapps/xwiki/WEB-INF" ;;
    *) XT_CONFIG_DIR=/etc/xwiki ;;
  esac
fi
export XT_BASE_URL XT_UNIT XT_DB_UNIT XT_CONFIG_DIR

# in_env <cmd...>: run a command in the container as root.
in_env() { docker exec -i "$XT_CONTAINER" "$@"; }
# in_env_sh <script>: run a shell script in the container.
in_env_sh() { docker exec -i "$XT_CONTAINER" bash -c "$1"; }

# http_code <path> [curl args...]: HTTP code of a request from inside the container, 000 if none.
http_code() {
  local path="$1"
  shift
  in_env curl -s -o /dev/null -w '%{http_code}' --max-time "${XT_HTTP_TIMEOUT:-30}" "$@" \
    "$XT_BASE_URL$path" || true
}

# wait_http <expected code> <timeout seconds> <path> [curl args...]
wait_http() {
  local expected="$1" timeout="$2" path="$3" end c
  shift 3
  end=$((SECONDS + timeout))
  while ((SECONDS < end)); do
    c="$(XT_HTTP_TIMEOUT=10 http_code "$path" "$@")"
    [ "$c" = "$expected" ] && return 0
    sleep 2
  done
  echo "wait_http: $path never answered $expected (last: $c)" >&2
  return 1
}

# jvm_pid: the servlet container's JVM (the unit's MainPID when it is a java process).
jvm_pid() {
  in_env_sh "pid=\$(systemctl show -p MainPID --value $XT_UNIT);
    [ \"\$pid\" != 0 ] && [ \"\$(cat /proc/\$pid/comm 2>/dev/null)\" = java ] && echo \$pid"
}

# wait_healthy [timeout]: XWiki answers 200 on its home page.
wait_healthy() { wait_http 200 "${1:-300}" /bin/view/Main/; }

# ---------------------------------------------------------------------------------------------
# Fault page: a Groovy page (Admin has programming rights) that misbehaves on request.
#   ?action=sleep&ms=N      answer after N ms (slow page)
#   ?action=status&code=N   answer with HTTP status N
#   ?action=deadlock        start two threads deadlocked on each other (visible in thread dumps)
#   ?action=hog&mb=N        keep N more MB of heap referenced (System property xinit.hog)
#   ?action=release         drop the heap hog
# ---------------------------------------------------------------------------------------------
install_fault_page() {
  local content
  content="$(cat <<'GROOVY'
{{groovy}}
def action = request.getParameter('action')
if (action == 'sleep') {
  Thread.sleep((request.getParameter('ms') ?: '1000') as long)
  println 'slept'
} else if (action == 'status') {
  response.setStatus((request.getParameter('code') ?: '500') as int)
  println 'status set'
} else if (action == 'deadlock') {
  def a = new Object(), b = new Object()
  def t1 = new Thread({ synchronized (a) { Thread.sleep(200); synchronized (b) {} } } as Runnable, 'xinit-deadlock-1')
  def t2 = new Thread({ synchronized (b) { Thread.sleep(200); synchronized (a) {} } } as Runnable, 'xinit-deadlock-2')
  [t1, t2].each { it.daemon = true; it.start() }
  println 'deadlock started'
} else if (action == 'hog') {
  def hog = System.properties.get('xinit.hog') ?: []
  System.properties.put('xinit.hog', hog)
  def mb = (request.getParameter('mb') ?: '100') as int
  // In a thread of its own: an OutOfMemoryError in this request's thread would be caught by the
  // Groovy macro and only shown in the page. Uncaught in a thread, the JVM logs it.
  def t = new Thread({ mb.times { hog << new byte[1024 * 1024] } } as Runnable, 'xinit-hog')
  t.daemon = true
  t.start()
  t.join()
  println "hog: ${hog.size()} MB"
} else if (action == 'release') {
  System.properties.remove('xinit.hog')
  println 'released'
}
{{/groovy}}
GROOVY
)"
  local xml
  xml="<page xmlns=\"http://www.xwiki.org\"><title>Xinit test faults</title><syntax>xwiki/2.1</syntax><content>$(
    sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' <<<"$content")</content></page>"
  local c
  c="$(in_env curl -s -o /dev/null -w '%{http_code}' --max-time 60 -u Admin:admin -X PUT \
    -H 'Content-Type: application/xml' --data-binary @- \
    "$XT_BASE_URL/rest/wikis/xwiki/spaces/XinitTest/pages/Faults" <<<"$xml")"
  [[ "$c" =~ ^20[12]$ ]] || { echo "install_fault_page: PUT answered $c" >&2; return 1; }
}

# fault_url <query>: path of the fault page with a query string.
fault_url() { echo "/bin/view/XinitTest/Faults?$1"; }

# ---------------------------------------------------------------------------------------------
# Faults on the process, the database and the configuration. Each fault_* has a heal_*.
# ---------------------------------------------------------------------------------------------
fault_kill_jvm()     { in_env kill -9 "$(jvm_pid)"; }
fault_freeze_jvm()   { in_env kill -STOP "$(jvm_pid)"; }
heal_freeze_jvm()    { in_env kill -CONT "$(jvm_pid)"; }
fault_stop_unit()    { in_env systemctl stop "$XT_UNIT"; }
heal_stop_unit()     { in_env systemctl start "$XT_UNIT"; }
fault_stop_db()      { in_env systemctl stop "$XT_DB_UNIT"; }
heal_stop_db()       { in_env systemctl start "$XT_DB_UNIT"; }

# A wrong DB password in hibernate.cfg.xml: XWiki can no longer connect after a restart.
fault_db_password() {
  in_env_sh "cp -a $XT_CONFIG_DIR/hibernate.cfg.xml $XT_CONFIG_DIR/hibernate.cfg.xml.xinit-test &&
    sed -i 's|<property name=\"hibernate.connection.password\">[^<]*<|<property name=\"hibernate.connection.password\">wrong-password<|' $XT_CONFIG_DIR/hibernate.cfg.xml &&
    systemctl restart $XT_UNIT"
}
heal_db_password() {
  in_env_sh "mv $XT_CONFIG_DIR/hibernate.cfg.xml.xinit-test $XT_CONFIG_DIR/hibernate.cfg.xml &&
    systemctl restart $XT_UNIT"
}

# JVM options go through JDK_JAVA_OPTIONS, which the java launcher reads itself: a JAVA_OPTS in
# the unit is overridden by the Tomcat start script, which sources /etc/default/tomcatN.

# A small heap: with the fault page's hog, a real java.lang.OutOfMemoryError.
fault_small_heap() {
  in_env_sh "mkdir -p /etc/systemd/system/$XT_UNIT.d &&
    printf '[Service]\nEnvironment=JDK_JAVA_OPTIONS=-Xmx${1:-768m}\n' \
      > /etc/systemd/system/$XT_UNIT.d/90-xinit-test-heap.conf &&
    systemctl daemon-reload && systemctl restart $XT_UNIT"
}
heal_small_heap() {
  in_env_sh "rm -f /etc/systemd/system/$XT_UNIT.d/90-xinit-test-heap.conf &&
    systemctl daemon-reload && systemctl restart $XT_UNIT"
}

# provoke_heap_oom [timeout]: fill the heap through the fault page, until the running JVM has
# logged a java.lang.OutOfMemoryError.
provoke_heap_oom() {
  # A JVM whose heap is nearly full collects garbage for a long time before it gives up,
  # longer still on a busy host.
  local end=$((SECONDS + ${1:-600})) count
  for _ in 1 2 3 4 5 6 7 8; do http_code "$(fault_url 'action=hog&mb=100')" >/dev/null; done
  while ((SECONDS < end)); do
    count="$(in_env_sh "journalctl -u $XT_UNIT --no-pager -o cat \
      --since \"\$(systemctl show -p ActiveEnterTimestamp --value $XT_UNIT)\" |
      grep -c 'java.lang.OutOfMemoryError'")" || true
    [ "${count:-0}" -ge 1 ] && return 0
    XT_HTTP_TIMEOUT=20 http_code "$(fault_url 'action=hog&mb=20')" >/dev/null
    sleep 2
  done
  echo "provoke_heap_oom: no java.lang.OutOfMemoryError in the journal of $XT_UNIT" >&2
  return 1
}

# A cgroup memory limit below the heap size: the kernel OOM killer kills the JVM before Java
# throws OutOfMemoryError. Without -Xmx the JVM would size its heap from the cgroup limit (25%).
fault_cgroup_memory() {
  in_env_sh "mkdir -p /etc/systemd/system/$XT_UNIT.d &&
    printf '[Service]\nMemoryMax=${1:-1200M}\nMemorySwapMax=0\nEnvironment=JDK_JAVA_OPTIONS=-Xmx4g\n' \
      > /etc/systemd/system/$XT_UNIT.d/90-xinit-test-memory.conf &&
    systemctl daemon-reload && systemctl restart $XT_UNIT"
}
heal_cgroup_memory() {
  in_env_sh "rm -f /etc/systemd/system/$XT_UNIT.d/90-xinit-test-memory.conf &&
    systemctl daemon-reload && systemctl restart $XT_UNIT"
}

# after_kill <pid of the killed JVM> [timeout seconds]: wait for what systemd makes of a JVM that
# the kernel killed, and print it: "restarted" when a new JVM runs, "failed" when the unit is left
# down. On cgroup v1 systemd only sees a process killed by a signal, and the units of the
# packages start it again. On cgroup v2 it ends the unit with the result oom-kill, which their
# Restart= does not cover.
after_kill() {
  local old="$1" end=$((SECONDS + ${2:-120})) state pid
  while ((SECONDS < end)); do
    state="$(in_env systemctl show -p ActiveState --value "$XT_UNIT")"
    pid="$(jvm_pid)" || pid=""
    if [ "$state" = failed ]; then
      echo failed
      return 0
    elif [ "$state" = active ] && [ -n "$pid" ] && [ "$pid" != "$old" ]; then
      echo restarted
      return 0
    fi
    sleep 2
  done
  echo "after_kill: $XT_UNIT is neither failed nor running a new JVM (state: $state)" >&2
  return 1
}

# heal_all: best effort, used by teardown so that one failed test does not poison the next.
heal_all() {
  in_env_sh "pid=\$(systemctl show -p MainPID --value $XT_UNIT); [ \"\$pid\" != 0 ] && kill -CONT \$pid
    [ -f $XT_CONFIG_DIR/hibernate.cfg.xml.xinit-test ] && mv $XT_CONFIG_DIR/hibernate.cfg.xml.xinit-test $XT_CONFIG_DIR/hibernate.cfg.xml
    restart=
    if ls /etc/systemd/system/$XT_UNIT.d/90-xinit-test-*.conf >/dev/null 2>&1; then
      rm -f /etc/systemd/system/$XT_UNIT.d/90-xinit-test-*.conf; systemctl daemon-reload; restart=1
    fi
    systemctl start $XT_DB_UNIT
    if [ -n \"\$restart\" ]; then systemctl restart $XT_UNIT; else systemctl is-active -q $XT_UNIT || systemctl start $XT_UNIT; fi
    true" >/dev/null 2>&1 || true
}

# ---------------------------------------------------------------------------------------------
# xinit itself. The repository is mounted at /src/xinit in the container. Its configuration is in
# a directory of its own, which each test file starts from scratch.

XT_XINIT_CONF_DIR=/run/xinit-test/etc
# The webapp of a WAR variant, which xinit cannot detect.
XT_WAR_WEBAPP_DIR="/var/lib/${XT_UNIT%.service}/webapps/xwiki"

# is_war: this variant is a WAR installation.
is_war() { [[ "$XT_VARIANT" == war-* ]]; }

# xinit_conf [lines...]: replace xinit's configuration by what this variant needs to be complete
# (nothing for a package, three lines for a WAR), followed by the given lines.
xinit_conf() {
  {
    if is_war; then
      printf '%s\n' "UNIT=$XT_UNIT" "WEBAPP_DIR=$XT_WAR_WEBAPP_DIR" "BASE_URL=$XT_BASE_URL"
    fi
    [ $# -eq 0 ] || printf '%s\n' "$@"
  } | in_env_sh "rm -rf $XT_XINIT_CONF_DIR && mkdir -p $XT_XINIT_CONF_DIR/instances &&
    cat > $XT_XINIT_CONF_DIR/xinit.conf"
}

# xinit <args...>: run xinit in the container as root. Sets $status, $output and $stderr.
xinit() {
  run --separate-stderr docker exec -e "XINIT_CONF_DIR=$XT_XINIT_CONF_DIR" "$XT_CONTAINER" \
    /src/xinit/bin/xinit "$@"
}

# db_password: the password of the database, from hibernate.cfg.xml.
db_password() {
  in_env cat "$XT_CONFIG_DIR/hibernate.cfg.xml" | python3 -c '
import re, sys
text = re.sub(r"<!--.*?-->", "", sys.stdin.read(), flags=re.S)
print(re.findall(r"connection\.password\">([^<]*)<", text)[0])'
}

# db_credentials [password]: write the credentials files of the db check, with the password of
# hibernate.cfg.xml unless another one is given.
db_credentials() {
  local password="${1:-}"
  [ -n "$password" ] || password="$(db_password)"
  [ -n "$password" ]
  printf '*:*:*:xwiki:%s\n' "$password" | in_env_sh "mkdir -p $XT_XINIT_CONF_DIR/credentials &&
    umask 077 && cat > $XT_XINIT_CONF_DIR/credentials/default.pgpass"
  printf '[client]\npassword=%s\n' "$password" | in_env_sh "umask 077 &&
    cat > $XT_XINIT_CONF_DIR/credentials/default.my.cnf"
}

# unpack <archive>: extract a report in the container, and set R to its directory there.
unpack() {
  in_env_sh "rm -rf /root/xinit-test-report && mkdir -m 700 /root/xinit-test-report &&
    tar -xzf '$1' -C /root/xinit-test-report"
  # shellcheck disable=SC2034  # read by the tests
  R="/root/xinit-test-report/$(in_env ls /root/xinit-test-report)"
}

# ---------------------------------------------------------------------------------------------
# A mail server in the container, which keeps what it is given: tests/integration/stub-smtp.pl.

XT_MAIL_DIR=/root/xinit-test-mail
# shellcheck disable=SC2034  # read by the tests
XT_MAIL_URL=smtp://127.0.0.1:2525

# smtp_start [<login>:<password>]: start it, with no mail kept. With a login, it asks for it.
smtp_start() {
  in_env_sh "systemctl stop xinit-test-smtp.service 2>/dev/null
    systemctl reset-failed xinit-test-smtp.service 2>/dev/null
    rm -rf $XT_MAIL_DIR && mkdir -m 700 $XT_MAIL_DIR &&
    systemd-run --quiet --unit xinit-test-smtp.service \
      perl /src/xinit/tests/integration/stub-smtp.pl 2525 $XT_MAIL_DIR $1 &&
    for try in \$(seq 20); do
      (exec 3<>/dev/tcp/127.0.0.1/2525) 2>/dev/null && exit 0
      sleep 0.5
    done
    exit 1"
}

# smtp_stop: stop it, and forget its mails.
smtp_stop() {
  in_env_sh "systemctl stop xinit-test-smtp.service 2>/dev/null
    systemctl reset-failed xinit-test-smtp.service 2>/dev/null
    rm -rf $XT_MAIL_DIR /root/xinit-test-attached.tar.gz; true"
}

# mails: how many mails it was given.
mails() { in_env_sh "ls $XT_MAIL_DIR 2>/dev/null | grep -c '^mail-[0-9]*\.eml\$' || true"; }

# mail <n>: the nth mail, without the CR at the end of its lines.
mail() { in_env_sh "tr -d '\r' <$XT_MAIL_DIR/mail-$1.eml"; }

# mail_header <n> <name>: a header of the nth mail.
mail_header() { mail "$1" | sed -n "1,/^\$/s/^$2: //p"; }

# mail_envelope <n>: who the nth mail was from and to, on one line.
mail_envelope() { in_env_sh "tr '\n' ' ' <$XT_MAIL_DIR/mail-$1.env"; }

# mail_attachment <n>: decode the attachment of the nth mail, in the container, and print where.
mail_attachment() {
  in_env_sh "umask 077; tr -d '\r' <$XT_MAIL_DIR/mail-$1.eml |
    awk '/^Content-Disposition: attachment/ { on = 1; next } on && /^--/ { on = 0 } on' |
    base64 -d >/root/xinit-test-attached.tar.gz && echo /root/xinit-test-attached.tar.gz"
}

# A receiver of webhooks in the container, which keeps what it is given:
# tests/integration/stub-http.pl.
XT_HOOK_DIR=/root/xinit-test-hook
# shellcheck disable=SC2034  # read by the tests
XT_HOOK_URL=http://127.0.0.1:2580

# hook_start [<status>]: start it, with no request kept. It answers 200, or the status.
hook_start() {
  in_env_sh "systemctl stop xinit-test-hook.service 2>/dev/null
    systemctl reset-failed xinit-test-hook.service 2>/dev/null
    rm -rf $XT_HOOK_DIR && mkdir -m 700 $XT_HOOK_DIR &&
    systemd-run --quiet --unit xinit-test-hook.service \
      perl /src/xinit/tests/integration/stub-http.pl 2580 $XT_HOOK_DIR ${1:-} &&
    for try in \$(seq 20); do
      (exec 3<>/dev/tcp/127.0.0.1/2580) 2>/dev/null && exit 0
      sleep 0.5
    done
    exit 1"
}

# hook_stop: stop it, and forget its requests.
hook_stop() {
  in_env_sh "systemctl stop xinit-test-hook.service 2>/dev/null
    systemctl reset-failed xinit-test-hook.service 2>/dev/null
    rm -rf $XT_HOOK_DIR; true"
}

# hooks: how many requests it was given.
hooks() { in_env_sh "ls $XT_HOOK_DIR 2>/dev/null | grep -c '^request-[0-9]*\.head\$' || true"; }

# hook_head <n>: the first line and the headers of the nth request.
hook_head() { in_env cat "$XT_HOOK_DIR/request-$1.head"; }

# hook <n> <python expression on d>: evaluate it on what the nth request carried, parsed as JSON,
# and print the result.
hook() {
  in_env cat "$XT_HOOK_DIR/request-$1.body" | python3 -c '
import json, sys
d = json.loads(sys.stdin.buffer.read().decode("utf-8"))
r = eval(sys.argv[1])
print("" if r is None else r)' "$2"
}

# webhook_file <line>...: write the credentials file of the webhook: its URL, then its headers.
webhook_file() {
  printf '%s\n' "$@" | in_env_sh "mkdir -p $XT_XINIT_CONF_DIR/credentials && umask 077 &&
    cat > $XT_XINIT_CONF_DIR/credentials/webhook"
}

# host_name: the name of the container, as bash has it.
host_name() { in_env_sh 'echo "$HOSTNAME"'; }

# journal_fields <since epoch> <event>: the entries xinit logged for an event since then, one
# "instance check status" line each.
journal_fields() {
  in_env_sh "journalctl -t xinit --since @$1 -o json XINIT_EVENT=$2" | python3 -c '
import json, sys
for line in sys.stdin:
    e = json.loads(line)
    print(e.get("XINIT_INSTANCE", "-"), e.get("XINIT_CHECK", "-"), e.get("XINIT_STATUS", "-"))'
}

# prom_valid: the standard input is in the text format of Prometheus.
prom_valid() { python3 "$BATS_TEST_DIRNAME/../prom-check.py"; }

# prom <series>: the value of a series of the standard input, written as
# xinit_x{xinit_instance="default"}.
prom() {
  SERIES="$1" awk 'index($0, ENVIRON["SERIES"] " ") == 1 { print substr($0, length(ENVIRON["SERIES"]) + 2) }'
}

# json <python expression on d>: evaluate it on $output parsed as JSON, and print the result.
# A null prints as an empty line.
json() {
  # shellcheck disable=SC2154  # $output is set by bats' run
  printf '%s\n' "$output" | python3 -c '
import json, sys
d = json.load(sys.stdin)
r = eval(sys.argv[1])
print("" if r is None else r)' "$1"
}

# rest_version: the version XWiki itself reports.
rest_version() {
  in_env curl -s --max-time 30 -H 'Accept: application/json' "$XT_BASE_URL/rest/" |
    python3 -c 'import json, sys; print(json.load(sys.stdin)["version"])'
}
