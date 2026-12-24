# Testing xinit

There are four test layers. All run through one command, `tests/run.sh`, which writes a
machine-readable summary. The layers:

| Layer | What | Where | Needs | Time |
|---|---|---|---|---|
| **lint** | `shellcheck -x -S warning` on the new tree (`bin/`, `lib/`) and the tests | host | shellcheck | seconds |
| **unit** | functions in isolation; external commands (`systemctl`, `curl`, `dpkg-query`, `psql`, `jcmd`) are fakes on `PATH`; inputs are real files from `tests/fixtures/` | host | bats | seconds |
| **integration** | xinit against a real XWiki in a systemd container, with faults injected | host → `docker exec` | bats, Docker, the test image | minutes |
| **container** | xinit with the official image of XWiki, as it is: not provisioned, no systemd | host → `docker` | bats, Docker, the images `xwiki:lts-postgres-tomcat` and `postgres:17` | minutes |

`xinit-application/` (1.3.x) is not linted or tested. It is legacy and is replaced in Phase 6.

## Running

```bash
tests/run.sh                                        # lint + unit + integration on tomcat10-pgsql + container
```

```bash
tests/run.sh --suite container                      # xinit with the official image of XWiki
```

```bash
tests/run.sh --suite lint --suite unit              # fast, no Docker
```

```bash
tests/run.sh --suite integration --variant tomcat10-pgsql --variant xjetty-pgsql
```

```bash
tests/run.sh --suite integration --filter 'S-HTTP' --reuse xinit-tomcat10-pgsql   # iterate on one area
```

- A missing image is built first. That takes about 10 minutes, once per variant; see
  [test-env.md](test-env.md).
- Each integration run uses a **fresh container** that is removed afterwards. Pass `--keep` to keep
  it, or `--reuse NAME` to run in a container you already started (faster, but state from earlier
  runs may leak into it).
- Behind an HTTPS-intercepting proxy, export `XINIT_TEST_CA` (see test-env.md).
- The container suite builds the image of xinit (`container/Dockerfile`), with packages of
  Debian: behind an HTTPS-intercepting proxy it needs `XINIT_TEST_CA` too.
- The container suite pulls its two images when they are missing. Others are named with
  `XINIT_TEST_OFFICIAL_IMAGE` and `XINIT_TEST_POSTGRES_IMAGE`. Each of its test files starts its
  own containers and removes them; what they printed is kept in the results as
  `container-<name>.log`.

### Results

`tests/results/<UTC timestamp>/` (git-ignored) contains:

- `summary.json`: **the file to read**.
  ```json
  {"overall":"failed","commit":"8c6a102","date":"…","results":[
    {"suite":"lint","status":"passed","passed":4,"failed":0,"skipped":0,"failures":[],"tap":"lint.tap"},
    {"suite":"integration-tomcat10-pgsql","status":"failed","passed":15,"failed":1,"skipped":6,
     "failures":["S-PROC-02 hung JVM is restarted once"],"tap":"integration-tomcat10-pgsql.tap"}]}
  ```
- `<suite>.tap`: the TAP stream, with timings. A failing test's diagnostics are the `#` lines under
  its `not ok` line.
- `<suite>.log` and `build-<variant>.log`: stderr of the tools.
- `journal-<variant>.log`: the container's whole journal (servlet container, database, xinit units).

The exit code is 0 when everything passed, 1 when a test failed, and 2 on a setup error: no bats,
no Docker, the image build failed, and so on.

## Procedure for an agent

Use this when asked to test xinit, or to verify a change.

1. Run `tests/run.sh --suite lint --suite unit`, and fix what fails before going further.
2. Run `tests/run.sh --suite integration` on the default variant. Add `--variant` for the variants
   the change touches: a profile change means that profile's variants, and a check change means at
   least one Tomcat and one xjetty variant.
3. Read `summary.json`. For each failure:
   - read its block in the `.tap` file;
   - then read `journal-<variant>.log` around the failure's time;
   - decide whether it is an xinit bug, a test bug, or an environment problem (image, network,
     host).
   - Never "fix" a failure by weakening the assertion, or by skipping the test without saying so.
4. Report:
   - the overall result and the commit;
   - the variants run;
   - each failure, with its scenario id, the cause and the evidence (log excerpt);
   - every test skipped because its phase is not implemented, counted, not listed.
5. Leave no containers behind, unless asked: run `tests/env/xwiki-env.sh list`.

`00-env.bats` checks the instance itself: the unit is active, there's no Distribution Wizard, and
the accounts work. **If it fails, no other result is meaningful.** Report an environment problem
instead.

## Writing tests

- File naming:
  - `00-env.bats` is the baseline;
  - `10-faults.bats` tests the fault library;
  - `<NN>-<area>.bats` holds xinit scenarios (`20-layout`, `30-check`, `40-watch`…).
- Each xinit scenario test starts with its scenario id from the catalogue below, for example
  `@test "S-HTTP-03 slow answer is warn, not crit"`, so that `--filter S-HTTP` selects an area.
- A scenario whose phase is not implemented yet calls `skip "Phase N"` as its first line. It is
  written as soon as the scenario is agreed, so the catalogue and the tests cannot drift apart.
- Every fault has a heal. `teardown` calls `heal_all`, so that a failing test doesn't break the
  next one.
- Assert on **xinit's machine output** (`--format json`, its exit code, files in its state dir),
  never on human-readable text. For a check result, assert its `status` and its `reason`.
- Integration helpers are in `tests/integration/helpers.bash`:
  - `in_env`, `in_env_sh`: run in the container;
  - `http_code`, `wait_http`, `wait_healthy`: query XWiki from inside the container;
  - `jvm_pid`: the unit's MainPID when it is a java process;
  - `xinit_conf [lines]`: write xinit's configuration in the container; `xinit <args>`: run xinit
    there; `json <expression>`: read its JSON output;
  - the `fault_*` and `heal_*` functions below.

Unit tests (`tests/unit/`) run xinit on the host, against the real files of each test image:
- `use_fixture <variant>` points xinit at a copy of `tests/fixtures/<variant>/` (`XINIT_ROOT`),
  with an empty configuration directory (`XINIT_CONF_DIR`).
- It also puts fakes of `systemctl`, `dpkg-query`, `ps`, `curl`, `df`, `journalctl`, `timeout`,
  `psql`, `mariadb`, `ss` and `getent` first on `PATH`. They answer as on a healthy instance, and `FAKE_*`
  variables change one answer: see `tests/unit/helpers.bash`.
- `tests/fixtures/journal/` holds the journal lines of real out-of-memory faults, and three
  real thread dumps taken five seconds apart, cut down to some twenty threads.
- The fake `curl` keeps each mail xinit gives it, with the options it read for it: `mails`,
  `mail`, `mail_header`, `mail_options` and `mail_attachment` read them. `FAKE_SMTP_EXIT` makes
  the sending fail.
- `use_state` gives xinit state and runtime directories of its own, a fake `logger`, which
  records the fields of a journal entry with its calls, and a fixed
  clock: xinit reads the time from `XINIT_TEST_NOW` when it is set, so a test moves in time without
  waiting. Alone, it is for the commands that need no XWiki installation. After `use_fixture`, it
  is for `xinit watch`, whose scenarios also run as unit tests: `kill` and `sleep` are fakes, so no
  real process gets a signal.
- In a fixture, `id` and `stat` are fakes too: xinit runs "as root" with a state directory that is
  root's, whoever runs the tests. `FAKE_UID` makes it another user.
- `xinit setup` writes under `XINIT_ROOT`, and its commands (`systemctl`, `systemd-sysusers`,
  `chown`) are fakes.

## Fault library

Each fault is verified by `10-faults.bats`, with no xinit involved.

| Fault | Injection | Symptom | Heal |
|---|---|---|---|
| slow page | fault page `?action=sleep&ms=N` | answers after N ms | — |
| HTTP status | fault page `?action=status&code=N` | answers N | — |
| frozen JVM | `kill -STOP <MainPID>` | requests time out (000), the process is still "active" | `kill -CONT` |
| killed JVM | `kill -9 <MainPID>` | connection refused, then systemd restarts it (the package unit has `Restart=on-abort`) | automatic |
| stopped unit | `systemctl stop <unit>` | connection refused, unit inactive | `systemctl start` |
| DB down | `systemctl stop postgresql\|mariadb` | XWiki answers errors | `systemctl start` |
| DB auth | wrong password in `hibernate.cfg.xml` + restart | XWiki never becomes healthy | restore the file + restart |
| deadlock | fault page `?action=deadlock` | `Found one Java-level deadlock` in a thread dump | restart |
| heap OOM | drop-in `JDK_JAVA_OPTIONS=-Xmx768m` + `provoke_heap_oom` (fault page `?action=hog`, repeated until the error is logged) | `java.lang.OutOfMemoryError` in the journal. The fault page fills the heap in a thread of its own: in the request's thread, the Groovy macro would catch the error and only show it in the page | remove the drop-in + restart |
| kernel OOM | drop-in `MemoryMax=1200M` + `JDK_JAVA_OPTIONS=-Xmx4g` + hog | the kernel's `oom-kill` message in the journal, then the JVM is restarted. systemd did not report the unit's result as `oom-kill` on the cgroup v1 host where this was verified | remove the drop-in + restart |

Two facts the faults (and xinit) depend on:
- JVM options go through `JDK_JAVA_OPTIONS`, which the `java` launcher reads itself. A `JAVA_OPTS`
  set in the unit is overridden by the Tomcat start script, which sources `/etc/default/tomcatN`.
- Without `-Xmx` the JVM sizes its heap from the cgroup limit (25%), so a memory limit alone gives
  a heap OOM, not a kernel OOM kill.

A cached page is still served while the database is down. Probes that must reach the database
request a page that was never loaded.

The fault page (`XinitTest.Faults`) is a Groovy page created at test time by `install_fault_page`
(Admin has programming rights). It is not part of the image.

Faults that depend on configuration rather than injection:
- disk space: a threshold above the current usage;
- DNS failure: a `BASE_URL` with an unresolvable host;
- TLS: a self-signed HTTPS front.

These are set up by the scenario itself.

## Scenario catalogue

What xinit must do. **Phase** is when the scenario becomes a required test. Expected results use
DESIGN.md's statuses and exit codes: 0 ok, 1 warn, 2 crit, 3 unknown.

### Layout and detection: `20-layout.bats`
| Id | Phase | Setup | Expected |
|---|---|---|---|
| S-LAYOUT-01 | 1 | each Debian variant, no xinit config | `xinit layout --format json` has the right `PROFILE`, `UNIT`, `WEBAPP_DIR=/usr/lib/xwiki`, `CONFIG_DIR=/etc/xwiki`, `PERMDIR=/var/lib/xwiki/data`, `BASE_URL`, `DB_TYPE`, `VERSION` (= `dpkg-query` of `xwiki-common`) |
| S-LAYOUT-02 | 1 | `UNIT=` / `BASE_URL=` set in config | config value wins; `source` is `config` |
| S-LAYOUT-03 | 1 | WAR variant, three config lines | complete layout |
| S-LAYOUT-04 | 1 | XWiki served at `/` (ROOT.xml) | `BASE_URL` has no `/xwiki` |
| S-LAYOUT-05 | 1 | unit stopped | layout still resolves; `JVM_PID` empty, not an error |
| S-LAYOUT-06 | 1 | unknown key in config | warning naming the key; exit 0 |

### Read-only checks: `30-check.bats`
| Id | Phase | Setup | Expected |
|---|---|---|---|
| S-CHECK-00 | 1 | healthy instance | every check `ok`, exit 0; the same when run with every file system read-only (`systemd-run -p ProtectSystem=strict`), so nothing is written |
| S-PROC-01 | 1 | stopped unit | `process` crit |
| S-PROC-03 | 1 | frozen JVM | `process` ok (still running), `http` crit |
| S-HTTP-01 | 1 | stopped unit | `http` crit, connection refused in the message |
| S-HTTP-02 | 1 | `BASE_URL` → fault page `status&code=503` | `http` crit, code 503 |
| S-HTTP-03 | 1 | fault page `sleep` > `HTTP_SLOW` and < `HTTP_TIMEOUT` | `http` warn, duration in the metrics |
| S-HTTP-04 | 1 | the Distribution Wizard redirect. A provisioned image never shows it, so this is a unit test, with the `Location` a fresh XWiki 18.9.0 really answers | `http` warn, reason `wizard` |
| S-HTTP-05 | 1 | right after a restart, polled until XWiki answers | `http` is warn (`starting`, then `initializing`), then ok; never crit |
| S-HTTP-06 | 1 | `BASE_URL` host does not resolve | `http` unknown, reason `dns`, not crit |
| S-HTTP-07 | 1 | basic auth through a netrc file | ok; the password is not in `ps` output during the check |
| S-REST-01 | 1 | healthy | `rest` ok, version = the package version |
| S-DB-01 | 1 | DB down | `db` crit |
| S-DB-02 | 1 | no credentials file; then one; then one with a wrong password | `db` ok `port-only` (the port alone is checked); ok `ok`; crit `login-failed` |
| S-DISK-01 | 1 | `DISK_WARN` above the current usage | `disk` warn |
| S-OOM-01 | 1 | heap OOM fault | `oom` crit, reason `heap` |
| S-OOM-02 | 1 | heap OOM fault, then restart | `oom` ok (OOM older than the last start) |
| S-OOM-03 | 1 | kernel OOM fault | `oom` warn, reason `kernel`. On cgroup v1 systemd has restarted XWiki: `process` ok. On cgroup v2 the unit of the package is left down: `process` crit, reason `failed` |
| S-OOM-04 | 1 | `xinit check oom` as a user who may not read the journal | `oom` unknown, reason `no-access`, not ok |
| S-OOM-05 | 4 | `LOG_SOURCE=file:…` with a heap error in the file; an older JVM; a host with a unit | `oom` crit, reason `heap`; ok when the error is older than the JVM or than `OOM_WINDOW`; the kernel's kills are still read from the journal when there is a unit |
| S-FMT-01 | 1 | any | `--format json` parses; `--format nagios` first line `XINIT <STATUS> - …` and exit code matches |

### Maintenance: `40-maint.bats`
| Id | Phase | Setup | Expected |
|---|---|---|---|
| S-MAINT-01 | 2 | `maint on --for 10m`, `status`, `off`, as root | on, then off; the instance's directory 0700 and its file 0600, root's; logged in the journal; a user who may not read the state gets an error, not "off" |
| S-MAINT-02 | 2 | the state directory belongs to another user | what root sets belongs to that user, who reads it |
| S-MAINT-03 | 2 | `maint on --for 3s`, wait | off by itself |

### Acting: `50-watch.bats` (run by root), `60-setup.bats` (the installed units)
| Id | Phase | Setup | Expected |
|---|---|---|---|
| S-PROC-02 | 2 | `xinit setup`, then killed JVM | systemd restarts it; one crash notification (journal); no `xinit watch` restart; a restart someone asks for is not notified |
| S-PROC-04 | 2 | `xinit setup`, then kernel OOM fault | systemd starts XWiki again on cgroup v1 and v2, and the crash is notified |
| S-WATCH-01 | 2 | frozen JVM, `RESTART_AFTER=3` | runs 1–2 only count; run 3 restarts once (a frozen JVM gives no thread dump) |
| S-WATCH-02 | 2 | a page that always answers 503, again after a restart | reason `cooldown`, no second restart |
| S-WATCH-03 | 2 | maintenance on, failing page | no restart; the failure is counted |
| S-WATCH-04 | 2 | maintenance `--for 3s`, wait | the maintenance no longer holds a restart back |
| S-WATCH-05 | 2 | a page that always answers 503, `MAX_RESTARTS=2`, no cooldown | 2 restarts, then reason `flapping`, one notification, no more restart |
| S-WATCH-06 | 2 | the lock is held | the run ends at once, reason `locked`, no check run |
| S-WATCH-07 | 2 | healthy runs | reason `healthy`, count 0, nothing restarted |
| S-WATCH-08 | 2 | a page that always answers 503 while the JVM runs, `RESTART_AFTER=1` | a thread dump of the running JVM is stored, 0600, before the restart |
| S-SETUP-01 | 2 | `setup --dry-run`, `setup`, `setup --undo` | the dry run writes nothing; after the undo, `systemctl cat <unit>` is identical to before and no unit or file of xinit is left |
| S-SETUP-02 | 2 | `setup` with `JVM_OPTS_APPEND`, restart | the JVM has `JDK_JAVA_OPTIONS` and says it picked it up; its command line is the same as before |
| S-SETUP-03 | 2 | `setup`, healthy | the job runs at once and a minute later, as `xinit`; every check could tell (`ok`), the db login included; root's `maint` writes as `xinit` |
| S-SETUP-03 | 2 | `setup`, a page that always answers 503 | XWiki is restarted through the path unit, with a thread dump; the `xinit` user cannot run `systemctl restart`; a request by another name does nothing; the content of a request is not read |
| S-SETUP-04 | 4 | `setup` with `LOG_SOURCE=file:` on a log file in a directory of the user of the JVM | an entry for logrotate; a rotation empties the file without replacing it, and its copy belongs to that user; no entry when logrotate already has one for the file, and the one of xinit is removed when another appears; `--undo` removes it; through a link that this user made to a directory of root, root reads nothing and gives logrotate nothing. On an image without logrotate (those with MariaDB), only that setup writes nothing |
| S-WARMUP-01 | 2 | `WARMUP_URLS` with two URLs | both answered after a restart, and after a crash (journal) |
| S-SEC-01 | 2 | `setup`, several runs | state and credentials are for their owner only; the database password is in the credentials file and nowhere else xinit wrote, and never in `/proc/*/cmdline` |
| S-MULTI-01 | 2 | a second instance whose "wiki" is a stub HTTP service | each has its job and its state; the stub failing gets the stub alone restarted; a maintenance and an undo of one leave the other |

### Diagnostics, notifications and metrics: `70-report.bats`, `80-notify.bats` (S-NOTIFY-09 in `60-setup.bats`), `85-metrics.bats`
| Id | Phase | Setup | Expected |
|---|---|---|---|
| S-REPORT-01 | 3 | healthy | archive 0600, with the layout, the results, the thread dumps, the end of the journal, the activity of the database; a stopped XWiki still gives a report, without thread dumps |
| S-REPORT-02 | 3 | a request whose URL holds the database password | the password appears nowhere in the archive (skipped when it is shorter than 8 characters) |
| S-REPORT-03 | 3 | deadlock fault | the summary names the deadlock |
| S-REPORT-04 | 3 | 30 concurrent requests on a slow page | summary of the most frequent URLs across request threads lists the slow page first |
| S-REPORT-05 | 3 | no `jcmd` (Debian packages ship a JRE) | three thread dumps taken through `SIGQUIT` and read from the journal |
| S-REPORT-06 | 3 | after `xinit setup`, `xinit report` by root | the archive is stored by the user of the job, and belongs to it |
| S-NOTIFY-01 | 3 | requests that do not end, `RESTART_AFTER=1`, a mail server that keeps its mails | XWiki is restarted; one mail, sent after the restart; the subject has the instance, the host and the check; lines end with CR LF and are ≤ 900 chars; the summary has the thread dumps, the URLs and the database; the report is attached; the database password is nowhere; the journal entry has its fields |
| S-NOTIFY-02 | 3 | heap OOM + restart, then a report by mail | the subject has `[OOM]`; after the restart it no longer has |
| S-NOTIFY-03 | 3 | a page that always answers 503, `RESTART_AFTER=1`, a receiver of webhooks that keeps its requests | XWiki is restarted; one `POST`, with the header of the credentials file and JSON that says what the mail says; the URL and the header are in no log; `slack` gives a short text, `matrix` a `PUT` with a transaction; a receiver that answers 403 gives exit 3 to `report --send` |
| S-NOTIFY-04 | 3 | the same notification twice within `NOTIFY_REPEAT` | one mail, two journal entries; `NOTIFY_REPEAT=0` mails each one |
| S-NOTIFY-05 | 3 | no mail server | XWiki is restarted all the same; the journal says the mail was not sent |
| S-NOTIFY-06 | 3 | a maintenance that lasts | no reminder before `MAINT_REMINDER_AFTER`; then one per `MAINT_REMINDER` |
| S-NOTIFY-07 | 3 | a `BASE_URL` whose host name does not resolve | reason `cannot-check` at `RESTART_AFTER` runs; one notification, with what the resolver says; no restart |
| S-NOTIFY-08 | 3 | `report --send`, a mail server that asks for a login | no mail and no login without TLS; with `MAIL_SMTP_TLS=no`, the login and the mail, the report attached; a wrong password gives exit 3 |
| S-NOTIFY-09 | 3 | `xinit setup` with `MAIL`, the JVM killed twice, then a page that always answers 503 | the crash unit mails the first crash, with a report that has the log and no thread dump, and holds the second back, without a second report; the job mails its restart with its own report |
| S-PROM-01 | 3 | `check --format prom`; `watch` with `PROM_TEXTFILE_DIR`, healthy, then a failed run during a maintenance; then a directory of another user | valid text format (`tests/prom-check.py`, and `promtool check metrics` when available); `check` writes nothing; the file is `xinit-<instance>.prom`, 0644, alone in its directory, with the statuses, the failed runs and the maintenance; root writes nothing in the directory of another user, says so once, and goes on |
| S-PROM-02 | 3 | `xinit setup` with `PROM_TEXTFILE_DIR`, a directory of root; then `setup` again, then `--undo` | the job writes `xinit-<instance>.prom` in `/var/cache/xinit` as `xinit`, and nothing in the directory of the collector; the link there leads to it from the start, and another user reads valid metrics through it, written again at each run; `--undo` removes the link and nothing else |

### Containers: `tests/container/` (Phase 4; the official `xwiki` image, not the systemd test image), and unit tests on its files
| Id | Phase | Setup | Expected |
|---|---|---|---|
| S-CONT-01 | 4 | xinit inside the official image, with a `HEALTHCHECK` | the layout is found with no configuration, profile `container`; every check runs; `check --health` exit 0, and Docker says `healthy`; nothing written; the report holds the log, and the JVM is asked for its thread dumps with a signal; no `systemctl` attempted |
| S-CONT-02 | 4 | frozen JVM; then the same during a maintenance | `check --health` exits 1 within the timeout, and Docker says `unhealthy` and restarts nothing; `healthy` again once the JVM runs; exit 0 during a maintenance |
| S-CONT-03 | 4 | sidecar with a shared PID namespace | the layout and the checks read the files of XWiki through its JVM, with `BASE_URL` configured; the report holds three thread dumps taken with `jattach` and the log of XWiki, and not the sockets of the sidecar; no added capability |
| S-CONT-04 | 4 | network-only sidecar | http/rest/db checks only, the others `unknown` |
| S-CONT-05 | 4 | just started | the grace period: never unhealthy from the start of the container until XWiki answers |
| S-CONT-06 | 4 | frozen JVM, xinit beside XWiki | by default: one notification `failing` with a report, reason `no-restart`, and nothing done to XWiki; with `CONTAINER_RESTART=signal`: `SIGTERM` and `SIGCONT`, `SIGKILL` after a minute, Docker starts XWiki again, and xinit finds it healthy |
| S-CONT-07 | 4 | the compose example | `xinit run` runs `xinit watch` at each interval, and records in its output; a run that fails does not end it; it stops with `SIGTERM`, and stops and starts without XWiki |

### Packaging and migration: `80-install.bats`
| Id | Phase | Setup | Expected |
|---|---|---|---|
| S-INST-01 | 6 | `make install DESTDIR=…` | exact file list; no write outside DESTDIR |
| S-INST-02 | 6 | `.deb` install, then purge | user and units created, then removed; `/etc/xinit` kept on remove, removed on purge |
| S-MIG-01 | 6 | 1.3.3 installed with its `install.sh` | `config migrate` + `setup --migrate`: same monitoring settings, 1.3 init script and cron disabled |
