# shellcheck shell=bash
# Helpers for the container tests: xinit with the official image of XWiki, as it is. Loaded by
# every tests/container/*.bats file (`load helpers`).
#
# tests/run.sh exports:
#   XC_PREFIX      the start of the names of what a test file creates
#   XC_OUT         the results directory, for the output of the containers
# Each test file starts what it needs in setup_file, and calls xc_cleanup in teardown_file.
#
# XWiki is not provisioned: the Distribution Wizard is pending, which the http check says with
# a warn. It answers a minute after its start.

bats_require_minimum_version 1.5.0

: "${XC_PREFIX:?XC_PREFIX is not set - run the tests through tests/run.sh}"
: "${XC_OUT:?XC_OUT is not set - run the tests through tests/run.sh}"

XC_REPO="$(cd "$BATS_TEST_DIRNAME/../.." && pwd)"
XC_XWIKI_IMAGE="${XINIT_TEST_OFFICIAL_IMAGE:-xwiki:lts-postgres-tomcat}"
XC_DB_IMAGE="${XINIT_TEST_POSTGRES_IMAGE:-postgres:17}"
# The names of what the tests create. The database is "db" on the network.
XC_NET="$XC_PREFIX-net"
XC_DB="$XC_PREFIX-db"
XC_XWIKI="$XC_PREFIX-xwiki"
# Not a secret: the database lives as long as the test.
XC_DB_PASSWORD=xinit-container-test
export XC_REPO XC_XWIKI_IMAGE XC_DB_IMAGE XC_NET XC_DB XC_XWIKI

# xc_run <name> <docker run arguments...>: start a container in the background, on the network
# of the tests, marked as theirs.
xc_run() {
  local name="$1"
  shift
  docker run -d --name "$name" --network "$XC_NET" --label "xinit-test=$XC_PREFIX" "$@" >/dev/null
}

# xc_start_db: create the network and start the database XWiki expects.
xc_start_db() {
  docker network create --label "xinit-test=$XC_PREFIX" "$XC_NET" >/dev/null
  xc_run "$XC_DB" --network-alias db -e POSTGRES_USER=xwiki -e POSTGRES_DB=xwiki \
    -e "POSTGRES_PASSWORD=$XC_DB_PASSWORD" "$XC_DB_IMAGE"
}

# xc_xwiki_args: print the arguments that tell the official image its database, one per line.
xc_xwiki_args() {
  printf '%s\n' -e DB_HOST=db -e DB_USER=xwiki -e DB_DATABASE=xwiki -e "DB_PASSWORD=$XC_DB_PASSWORD"
}

# xc_cleanup [image...]: keep the output of the containers of this file, then remove them, the
# network, and the images named.
xc_cleanup() {
  local name
  for name in $(docker ps -a --filter "label=xinit-test=$XC_PREFIX" --format '{{.Names}}'); do
    docker logs "$name" >"$XC_OUT/container-$name.log" 2>&1 || true
    docker rm -f -v "$name" >/dev/null 2>&1 || true
  done
  docker network rm "$XC_NET" >/dev/null 2>&1 || true
  for name in "$@"; do
    docker rmi "$name" >/dev/null 2>&1 || true
  done
}

# xc_build_sidecar <tag>: build the image of xinit, container/Dockerfile.
#
# Behind a proxy that intercepts HTTPS (XINIT_TEST_CA, see docs/test-env.md), the packages come
# through it: the build uses the network of the host, where the proxy listens, and a base image
# that trusts its certificate.
xc_build_sidecar() {
  local tag="$1" args=() base context
  if [ -n "${XINIT_TEST_CA:-}" ]; then
    base="xinit-test/debian-ca:$XC_PREFIX"
    context="$BATS_FILE_TMPDIR/debian-ca"
    mkdir -p "$context"
    cp -- "$XINIT_TEST_CA" "$context/ca.crt"
    printf '%s\n' 'FROM debian:13-slim' 'COPY ca.crt /etc/ssl/xinit-test-ca.crt' \
      'RUN echo "Acquire::https::CaInfo \"/etc/ssl/xinit-test-ca.crt\";" >/etc/apt/apt.conf.d/99xinit-test \' \
      ' && sed -i "s|http://deb.debian.org|https://deb.debian.org|" /etc/apt/sources.list.d/debian.sources' \
      >"$context/Dockerfile"
    docker build -q -t "$base" "$context" >/dev/null
    args=(--network host --build-arg "BASE_IMAGE=$base" --build-arg HTTPS_PROXY --build-arg https_proxy)
  fi
  docker build -q "${args[@]}" -f "$XC_REPO/container/Dockerfile" -t "$tag" "$XC_REPO" >/dev/null
}

# in_xwiki <command...>: run a command in the container of XWiki.
in_xwiki() { docker exec -i "$XC_XWIKI" "$@"; }

# wait_for <seconds> <command...>: run the command every two seconds until it succeeds.
wait_for() {
  local end=$(($(date +%s) + $1))
  shift
  until "$@"; do
    [ "$(date +%s)" -lt "$end" ] || return 1
    sleep 2
  done
}

# docker_health <container>: print what Docker says of its health: starting, healthy, unhealthy.
docker_health() { docker inspect -f '{{.State.Health.Status}}' "$1"; }
# docker_health_is <container> <status>
docker_health_is() { [ "$(docker_health "$1")" = "$2" ]; }

# jvm_age: print for how many seconds the JVM of XWiki has run.
jvm_age() { in_xwiki ps -o etimes= -p 1 | tr -d ' '; }

# unpack_report <container> <archive in it>: extract a report on the host, and set R to its
# directory.
unpack_report() {
  rm -rf "$BATS_TEST_TMPDIR/report"
  mkdir "$BATS_TEST_TMPDIR/report"
  docker exec "$1" cat "$2" | tar -xzf - -C "$BATS_TEST_TMPDIR/report"
  local found=("$BATS_TEST_TMPDIR"/report/*)
  [ "${#found[@]}" -eq 1 ]
  # shellcheck disable=SC2034  # for the test
  R="${found[0]}"
}

# json <python expression on d>: evaluate it on $output parsed as JSON, and print the result.
json() {
  # shellcheck disable=SC2154  # $output is set by bats' run
  printf '%s\n' "$output" | python3 -c '
import json, sys
d = json.load(sys.stdin)
r = eval(sys.argv[1])
print("" if r is None else r)' "$1"
}
# of <check>: print "status reason" of a check in $output.
of() { json "[r['status'] + ' ' + r['reason'] for r in d['results'] if r['check'] == '$1'][0]"; }
