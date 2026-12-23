#!/usr/bin/env bash
# Copy the files and command outputs xinit reads from a test image into tests/fixtures/<variant>/.
#
# Usage: tests/fixtures/collect.sh [variant...]     (default: every variant in tests/env/variants
#                                                    whose image exists locally, and the
#                                                    official image of XWiki when it is there)
#
# For each variant it starts a disposable container, waits for XWiki, copies the files, replaces
# secrets with REDACTED, and removes the container. See README.md for the layout of the result.
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ENV_SH="$HERE/../env/xwiki-env.sh"

die() { echo "collect: $*" >&2; exit 1; }

# The files to copy, one path per line, for a variant. Missing files are skipped.
files_for() {
  local variant=$1 n
  case "$variant" in
    war-tomcat*)
      n=${variant#war-tomcat}; n=${n%%-*}
      printf '%s\n' \
        "/var/lib/tomcat$n/webapps/xwiki/WEB-INF/hibernate.cfg.xml" \
        "/var/lib/tomcat$n/webapps/xwiki/WEB-INF/xwiki.properties" \
        "/var/lib/tomcat$n/webapps/xwiki/META-INF/extension.xed" \
        "/etc/tomcat$n/server.xml" \
        "/etc/default/tomcat$n"
      ;;
    tomcat*)
      n=${variant#tomcat}; n=${n%%-*}
      printf '%s\n' \
        /etc/xwiki/hibernate.cfg.xml \
        /etc/xwiki/xwiki.properties \
        "/etc/tomcat$n/Catalina/localhost/xwiki.xml" \
        "/etc/tomcat$n/server.xml" \
        "/etc/default/tomcat$n" \
        /usr/lib/xwiki/META-INF/extension.xed
      ;;
    xjetty*)
      printf '%s\n' \
        /etc/xwiki/hibernate.cfg.xml \
        /etc/xwiki/xwiki.properties \
        /etc/xwiki/xjetty-web.xml \
        /usr/lib/xwiki-jetty/start.d/xwiki.ini \
        /usr/lib/xwiki/META-INF/extension.xed
      ;;
    *) die "unknown variant family: $variant" ;;
  esac
}

unit_for() {
  local variant=${1#war-}
  case "$variant" in
    tomcat*) echo "${variant%%-*}" ;;
    xjetty*) echo xwiki ;;
  esac
}

collect() {
  local variant=$1 name="xinit-fixtures-$1" out="$HERE/$1" unit hib password
  unit=$(unit_for "$variant")
  docker image inspect "xinit-test/xwiki:$variant" >/dev/null 2>&1 \
    || die "no image for $variant: build it with tests/env/xwiki-env.sh build $variant"

  echo "== $variant"
  docker rm -f "$name" >/dev/null 2>&1 || true
  "$ENV_SH" start "$variant" "$name" >/dev/null
  # shellcheck disable=SC2064  # expand $name now
  trap "docker rm -f '$name' >/dev/null 2>&1 || true" EXIT
  "$ENV_SH" wait "$name" >/dev/null

  rm -rf "$out"
  mkdir -p "$out/cmd"

  # Files. -h copies what a symlink points to: the package links Tomcat's context file to
  # /etc/xwiki, and an absolute link would dangle in the fixture tree.
  files_for "$variant" | docker exec -i "$name" \
    tar -ch --ignore-failed-read -T - -f - 2>/dev/null | tar -x -C "$out" -f -

  # Command outputs.
  in_c() { docker exec "$name" "$@"; }
  in_c systemctl show "$unit" > "$out/cmd/systemctl-show-$unit.txt"
  in_c systemctl cat "$unit" > "$out/cmd/systemctl-cat-$unit.txt"
  in_c sh -c "dpkg-query -W -f '\${Package}\t\${Version}\t\${db:Status-Abbrev}\n' \
    'xwiki*' 'tomcat*' 2>/dev/null || true" > "$out/cmd/dpkg-query.txt"
  # The unit's processes, without their arguments: which one is MainPID, which one is java.
  in_c sh -c "ps -o pid,ppid,user,comm -u \"\$(systemctl show -p User --value $unit)\"" \
    > "$out/cmd/ps-unit-user.txt"
  in_c cat /proc/1/comm > "$out/cmd/proc-1-comm.txt"
  in_c sh -c 'systemd-detect-virt --container || true' > "$out/cmd/systemd-detect-virt.txt"

  # extension.xed lists every bundled extension (~300 KB). Only its header is read.
  local xed
  xed=$(find "$out" -name extension.xed)
  [ -n "$xed" ] || die "$variant: extension.xed not found"
  { sed -n '1,/<\/summary>/p' "$xed"; echo '    <!-- truncated by tests/fixtures/collect.sh -->'
      echo '</extension>'; } > "$xed.tmp"
  mv "$xed.tmp" "$xed"

  # Redact the database password, then check the real one is nowhere in the fixtures.
  hib=$(find "$out" -name hibernate.cfg.xml)
  [ -n "$hib" ] || die "$variant: hibernate.cfg.xml not found"
  password=$(python3 - "$hib" <<'PYEOF'
import re, sys
text = re.sub(r'<!--.*?-->', '', open(sys.argv[1]).read(), flags=re.S)
found = re.findall(r'name="(?:hibernate\.)?connection\.password">([^<]*)<', text)
print(found[0] if found else '')
PYEOF
)
  sed -i -E 's#(name="(hibernate\.)?connection\.password">)[^<]*<#\1REDACTED<#' "$hib"
  if [ "${#password}" -ge 6 ] && grep -rqF -- "$password" "$out"; then
    die "$variant: the database password is still present in $out"
  fi

  chmod -R u=rwX,go=rX "$out"
  docker rm -f "$name" >/dev/null
  trap - EXIT
  (cd "$out" && find . -type f | sort | sed 's#^\./#   #')
}

# The official image of XWiki (https://hub.docker.com/_/xwiki), for the container profile. It is
# not one of the test images: there is no systemd in it, and the JVM is its first process. Its
# entry point writes the configuration before the JVM starts, so no database is needed here.
OFFICIAL_IMAGE="${XINIT_TEST_OFFICIAL_IMAGE:-xwiki:lts-postgres-tomcat}"
OFFICIAL_FIXTURE=docker-postgres-tomcat

collect_official() {
  local name="xinit-fixtures-official" out="$HERE/$OFFICIAL_FIXTURE" xed hib
  local password="Fixture-Pa55word"
  docker image inspect "$OFFICIAL_IMAGE" >/dev/null 2>&1 \
    || die "no image $OFFICIAL_IMAGE: pull it with docker pull $OFFICIAL_IMAGE"

  echo "== $OFFICIAL_FIXTURE ($OFFICIAL_IMAGE)"
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker run -d --name "$name" -e "DB_PASSWORD=$password" "$OFFICIAL_IMAGE" >/dev/null
  # shellcheck disable=SC2064  # expand $name now
  trap "docker rm -f '$name' >/dev/null 2>&1 || true" EXIT
  local tries=0
  until [ "$(docker exec "$name" cat /proc/1/comm 2>/dev/null)" = java ]; do
    tries=$((tries + 1))
    [ "$tries" -le 60 ] || die "$OFFICIAL_IMAGE: the JVM did not start"
    sleep 1
  done

  rm -rf "$out"
  mkdir -p "$out/cmd"
  printf '%s\n' \
    /usr/local/tomcat/webapps/ROOT/WEB-INF/hibernate.cfg.xml \
    /usr/local/tomcat/webapps/ROOT/WEB-INF/xwiki.properties \
    /usr/local/tomcat/webapps/ROOT/META-INF/extension.xed \
    /usr/local/tomcat/conf/server.xml |
    docker exec -i "$name" tar -ch --ignore-failed-read -T - -f - 2>/dev/null | tar -x -C "$out" -f -

  in_c() { docker exec "$name" "$@"; }
  # Every process of the container, without its arguments: the first one is the JVM.
  in_c ps -e -o pid,ppid,user,comm > "$out/cmd/ps-unit-user.txt"
  in_c cat /proc/1/comm > "$out/cmd/proc-1-comm.txt"
  in_c sh -c "dpkg-query -W -f '\${Package}\t\${Version}\t\${db:Status-Abbrev}\n' \
    'xwiki*' 'tomcat*' 2>/dev/null || true" > "$out/cmd/dpkg-query.txt"
  in_c sh -c 'command -v systemctl journalctl jcmd jattach psql mariadb ss || true' \
    > "$out/cmd/commands.txt"

  xed="$out/usr/local/tomcat/webapps/ROOT/META-INF/extension.xed"
  [ -f "$xed" ] || die "$OFFICIAL_FIXTURE: extension.xed not found"
  { sed -n '1,/<\/summary>/p' "$xed"; echo '    <!-- truncated by tests/fixtures/collect.sh -->'
      echo '</extension>'; } > "$xed.tmp"
  mv "$xed.tmp" "$xed"

  hib="$out/usr/local/tomcat/webapps/ROOT/WEB-INF/hibernate.cfg.xml"
  [ -f "$hib" ] || die "$OFFICIAL_FIXTURE: hibernate.cfg.xml not found"
  sed -i -E 's#(name="(hibernate\.)?connection\.password">)[^<]*<#\1REDACTED<#' "$hib"
  if grep -rqF -- "$password" "$out"; then
    die "$OFFICIAL_FIXTURE: the database password is still present in $out"
  fi

  chmod -R u=rwX,go=rX "$out"
  docker rm -f "$name" >/dev/null
  trap - EXIT
  (cd "$out" && find . -type f | sort | sed 's#^\./#   #')
}

if [ $# -eq 0 ]; then
  docker image inspect "$OFFICIAL_IMAGE" >/dev/null 2>&1 && set -- "$OFFICIAL_FIXTURE"
  while read -r variant _; do
    case "$variant" in ''|'#'*) continue ;; esac
    docker image inspect "xinit-test/xwiki:$variant" >/dev/null 2>&1 && set -- "$@" "$variant"
  done < "$HERE/../env/variants"
fi
[ $# -gt 0 ] || die "no variant given and no local test image found"

for variant in "$@"; do
  if [ "$variant" = "$OFFICIAL_FIXTURE" ]; then
    collect_official
  else
    collect "$variant"
  fi
done
