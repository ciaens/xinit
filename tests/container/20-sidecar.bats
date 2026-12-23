#!/usr/bin/env bats
# xinit in a container of its own, beside the official image of XWiki, which joins its PID
# namespace: the image of container/Dockerfile.

load helpers

IMAGE="xinit-test/xinit-sidecar:$XC_PREFIX"
SIDECAR="$XC_PREFIX-xinit"

setup_file() {
  local args
  xc_build_sidecar "$IMAGE"
  xc_start_db
  # The sidecar first: XWiki joins its PID namespace, and can stop and start again without it.
  xc_run "$SIDECAR" --init --entrypoint sleep -e XINIT_BASE_URL=http://xwiki:8080 "$IMAGE" infinity
  mapfile -t args < <(xc_xwiki_args)
  xc_run "$XC_XWIKI" "${args[@]}" --network-alias xwiki --pid "container:$SIDECAR" "$XC_XWIKI_IMAGE"
}

teardown_file() {
  xc_cleanup "$IMAGE" "xinit-test/debian-ca:$XC_PREFIX"
}

in_sidecar() { docker exec -i "$SIDECAR" "$@"; }
# xwiki_answers: XWiki has started: the one of the official image shows its wizard.
xwiki_answers() {
  run --separate-stderr in_sidecar xinit check --format json http
  [ "$(of http)" = "warn wizard" ]
}

@test "S-CONT-03 a sidecar finds XWiki through the JVM it sees, with its URL as only setting" {
  wait_for 300 xwiki_answers
  run --separate-stderr in_sidecar xinit layout --format json
  [ "$status" -eq 0 ]
  [ "$(json "d['layout']['PROFILE']['value']")" = container ]
  [ "$(json "d['layout']['BASE_URL']['source']")" = config ]
  [ "$(json "d['layout']['WEBAPP_DIR']['value']")" = /usr/local/tomcat/webapps/ROOT ]
  [ "$(json "d['layout']['DB_HOST']['value']")" = db ]
  [ "$(json "d['layout']['LOG_SOURCE']['value']")" = file:/usr/local/xwiki/data/logs/xwiki.log ]
  [ "$(json "d['layout']['JVM_PID']['value']")" = "$(in_sidecar pgrep -o -x java)" ]

  run --separate-stderr in_sidecar xinit check --format json
  [ "$status" -eq 1 ]
  [ "$(of process)" = "ok running" ]
  [ "$(of http)" = "warn wizard" ]
  [ "$(of rest)" = "ok ok" ]
  [ "$(of oom)" = "ok ok" ]
  [ "$(of db)" = "ok port-only" ]
  [ "$(of disk)" = "ok ok" ]
}

@test "S-CONT-03 the report of a sidecar holds thread dumps of the JVM, and the log of XWiki" {
  run --separate-stderr in_sidecar xinit report --output /tmp/report.tar.gz --format json
  [ "$status" -eq 0 ]
  [ "$(json "d['thread_dumps']")" = 3 ]
  [ "$(json "d['sections']['threads']")" = ok ]
  [ "$(json "d['sections']['log']")" = ok ]
  [ "$(json "d['sections']['jvm']")" = ok ]
  [ "$(json "d['sections']['disk']")" = ok ]
  # Each container has its network: the sockets of the sidecar are not those of XWiki.
  [[ "$(json "d['sections']['sockets']")" == skipped:* ]]
  unpack_report "$SIDECAR" /tmp/report.tar.gz
  for n in 1 2 3; do
    [ "$(grep -c '^Full thread dump ' "$R/threads/dump-$n.txt")" = 1 ]
    # The threads of XWiki, with what the summary needs of each.
    grep -q '^"main" .* cpu=[0-9.]*ms .* nid=' "$R/threads/dump-$n.txt"
  done
  grep -q "^Thread dumps: 3 " "$R/summary.txt"
  grep -q "^20[0-9][0-9]-[0-9][0-9]-[0-9][0-9] " "$R/log.txt"
  grep -q "permanent directory of XWiki" "$R/disk.txt"
  # The JVM got no signal for that: nothing in the output of its container.
  [ "$(docker logs "$XC_XWIKI" 2>&1 | grep -c '^Full thread dump ' || true)" = 0 ]
}

@test "S-CONT-03 the sidecar needs no added capability" {
  [ "$(docker inspect -f '{{.HostConfig.CapAdd}} {{.HostConfig.Privileged}}' "$SIDECAR")" = "[] false" ]
}

@test "S-CONT-04 a sidecar that shares nothing checks what the network shows" {
  local settings=(-e XINIT_PROFILE=container -e XINIT_BASE_URL=http://xwiki:8080
    -e XINIT_DB_TYPE=postgresql -e XINIT_DB_HOST=db -e XINIT_DB_PORT=5432)
  run --separate-stderr docker run --rm --network "$XC_NET" "${settings[@]}" \
    -e XINIT_CHECKS="http rest db" "$IMAGE" check --format json
  [ "$status" -eq 1 ]
  [ "$(json "' '.join(r['check'] for r in d['results'])")" = "http rest db" ]
  [ "$(of http)" = "warn wizard" ]
  [ "$(of rest)" = "ok ok" ]
  [ "$(of db)" = "ok port-only" ]
  # The others cannot tell, and say so. The wizard is a warn, which is worse than not knowing.
  run --separate-stderr docker run --rm --network "$XC_NET" "${settings[@]}" "$IMAGE" check --format json
  [ "$status" -eq 1 ]
  [ "$(of process)" = "unknown no-jvm" ]
  [ "$(of oom)" = "unknown no-journal" ]
  [ "$(of disk)" = "unknown no-permdir" ]
}
