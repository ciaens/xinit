# Xinit 2 — Design

Status: **proposal** (to be validated before Phase 1 starts). It replaces the 1.3.x code base. The
`rework-systemd-xjetty-tomcat10` branch is not a base: a few of its ideas are reused, listed in
[Reused from the rework branch](#reused-from-the-rework-branch).

## 1. Goals

Xinit monitors **one or more XWiki instances**. It reports on their health and, when allowed, fixes
them. It must work for:

| Install type | How XWiki runs | What xinit can do |
|---|---|---|
| **Debian/Ubuntu package, Tomcat** (`xwiki-tomcat{10,11}-*`) | `tomcatN.service`, plus the drop-in `xwiki-tomcatN-systemd.conf` | everything |
| **Debian/Ubuntu package, Jetty** (`xwiki-xjetty-*`) | `xwiki.service` | everything |
| **WAR** in any servlet container (distribution Tomcat, a tarball Tomcat or Jetty, any distro) | a systemd unit the admin names, or start/stop commands | everything, once the admin declares the unit, webapp directory and log location |
| **Container: in the XWiki container** | PID 1 is the servlet container, there is no systemd | checks and diagnostics only; the orchestrator restarts |
| **Container: sidecar** | a separate container in the same pod or compose project | HTTP and DB checks; JVM diagnostics if the PID namespace is shared |

Non-goals:
- Installing XWiki or the servlet container.
- Replacing the init system. systemd restarts a dead process better than any poller.
- Replacing a full monitoring stack. Xinit plugs into Nagios and Prometheus; it does not replace them.

## 2. Principles

1. **Use the platform, don't re-implement it.**
   - Process supervision belongs to systemd (`Restart=on-failure`, `OnFailure=`).
   - Logs come from journald, or from the declared log file.
   - Scheduling uses systemd timers. There is no cron fallback: every supported distribution
     has systemd.
   - Restricted restart rights use a systemd path unit, which every systemd has. polkit and sudo
     would be added dependencies.
   - Secrets use systemd credentials or 0600 files.
   - Thread dumps use `jcmd` when it is there. The XWiki Debian packages only pull in a JRE, which
     has no `jcmd`; then xinit uses `kill -3` and reads the dump from the journal or the declared
     log, in the window between before and after the signal.
2. **Checks are read-only. Actions are separate and explicit.**
   - `xinit check` never changes anything.
   - `xinit watch`, run by the timer, is the only command that decides to act, and only within a
     restart policy: N consecutive failures, a cooldown, maintenance mode, and a lock.
3. **Describe the install, then act on the description.**
   - Detection produces a *layout*: the unit, webapp dir, permanent dir, config dir, logs, DB, URL
     and Java.
   - Every key can be overridden in the configuration.
   - `xinit layout` prints the result, so a wrong guess is visible and can be fixed in one line.
   - No code path greps for paths on its own.
4. **Machine-readable first.** Every check has a stable id, a status (`ok`/`warn`/`crit`/`unknown`),
   a message and metrics. The same result is rendered as text, JSON, Nagios, Prometheus textfile or
   a container health exit code.
5. **Never modify files owned by packages.**
   - Configuration goes into drop-ins (`/etc/systemd/system/<unit>.d/50-xinit.conf`) or into xinit's
     own files.
   - Everything is reversible with `xinit setup --undo`.
6. **Safe by default.**
   - No passwords on command lines.
   - No world-readable reports.
   - No `eval` of configuration values; the configuration is parsed, not sourced.
   - No `--insecure` unless the admin configures it.
   - `--location-trusted` is never used.
7. **Portable Bash.**
   - Bash ≥ 4.4, coreutils, `curl`, `awk`; `ss` from iproute2.
   - Optional tools: `jcmd` (comes with the JDK), `psql`/`mariadb`/`mysql`, `systemctl`,
     `journalctl`, a mail server that `curl` can reach by SMTP.
   - Each optional feature degrades with a clear `unknown` result when its tool is missing.

## 3. Architecture

```
            ┌──────────── xinit (CLI, /usr/bin/xinit) ────────────┐
            │ check | watch | report | layout | setup | maint ... │
            └───────────────┬─────────────────────────────────────┘
                            │ sources only what the command needs
  lib/core.sh     config parsing, logging, locking, state, output renderers
  lib/layout.sh   detection + overrides  →  the layout (associative array)
  lib/profiles/   debian-tomcat.sh  debian-xjetty.sh  war.sh  container.sh
  lib/checks/     http.sh  process.sh  jvm.sh  db.sh  disk.sh  xwiki.sh  oom.sh ...
  lib/actions.sh  restart (systemctl / custom command), maintenance, warmup
  lib/report.sh   diagnostics bundle (jcmd, journal, ss, DB activity, disk, config summary)
  lib/notify/     mail.sh  webhook.sh  journal.sh
```

### 3.1 Instances

An **instance** is one monitored XWiki.
- Its config is `/etc/xinit/instances/<name>.conf`. The default instance `default` may also be
  configured in `/etc/xinit/xinit.conf`.
- Its state is in `/var/lib/xinit/<name>/` (failure counters, last results, reports).
- Every command takes `-i <name>`. With one instance there is nothing to type.

This covers XINIT-2 (several XWiki instances on one host) from day one.

### 3.2 Profiles and the layout

A profile has two functions:
- `detect` returns a confidence score.
- `fill` sets layout keys it can derive.

The highest-scoring profile wins, unless `PROFILE=` is set. Detection sources:
- package database: `dpkg-query -W` / `rpm -q`;
- `systemctl show <unit> -p MainPID,FragmentPath,DropInPaths,Environment,ExecStart`;
- the Tomcat context file (`docBase`) / Jetty web xml;
- `/proc/<pid>/cmdline` and `/proc/<pid>/environ` for the JVM.

| Layout key | Debian Tomcat | Debian xjetty | WAR (admin declares) | Container |
|---|---|---|---|---|
| `UNIT` | `tomcatN.service` | `xwiki.service` | required (or `START_CMD`/`STOP_CMD`) | none |
| `WEBAPP_DIR` | `/usr/lib/xwiki` (from `docBase`) | `/usr/lib/xwiki` | required | `/usr/local/tomcat/webapps/ROOT` (official image) |
| `CONFIG_DIR` | `/etc/xwiki` | `/etc/xwiki` | `$WEBAPP_DIR/WEB-INF` | `$WEBAPP_DIR/WEB-INF` |
| `PERMDIR` | from `xwiki.properties` `environment.permanentDirectory` (`/var/lib/xwiki/data`) | same | same | `/usr/local/xwiki/data` |
| `LOG_SOURCE` | `journal:tomcatN.service` | `journal:xwiki.service` / `/var/log/xwiki/*.jetty.log` | declared | container stdout |
| `JVM_PID` | `systemctl show -p MainPID` | same | same, else from a pid file | PID of `java`, or via a shared PID namespace |
| `BASE_URL` | `http://localhost:8080/xwiki` (port from `server.xml`) | from the Jetty config | required | `http://localhost:8080` |
| `DB_TYPE`/`DB_*` | parsed from `hibernate.cfg.xml` (active, un-commented block) | same | same | env vars `DB_HOST`… or `hibernate.cfg.xml` |

The XWiki version comes from `WEB-INF/../META-INF/extension.xed`, or from the REST root
(`/rest/`) when the webapp isn't on disk (sidecar). `version.properties` no longer exists in 18.x.

### 3.3 Checks

| id | What | Default |
|---|---|---|
| `process` | the unit is active and its MainPID is a JVM; uptime | on (off in sidecar) |
| `http` | `BASE_URL` (or `CHECK_URLS`): code ∈ expected, total time < threshold; detects the Distribution Wizard redirect and the "XWiki is initializing" page | on |
| `rest` | `/rest/` answers and reports the expected version | on |
| `jvm` | via `jcmd`: heap usage after GC, GC time ratio, thread count, deadlocks | on if `jcmd` and the PID are reachable |
| `oom` | heap OOM in the journal since the JVM started (crit); kernel OOM-kill of a process of the unit (warn), both time-bounded | on |
| `db` | the database port accepts connections; with credentials from a 0600 file and a client, login + trivial query. Later: connection count vs the pool limit | on |
| `disk` | free space and inodes on the permanent dir. Later: the DB data dir and the log dir | on |
| `solr` | embedded Solr core sizes / remote Solr ping | later |
| `config` | the 1.3 `check-install` checks rewritten: permissions of the files holding secrets, encoding, short URLs coherence, superadmin enabled (warn), `xwiki.cfg` secrets left at default | on demand (`xinit check --deep`) |

A check function reads the layout. It records a result (check, status, reason, message, metrics)
and never exits the process. The `reason` is a short word for programs, such as `refused` or
`timeout`: the restart policy and the tests rely on it, not on the message. The statuses, reasons
and metrics of the implemented checks are in [checks.md](checks.md).

### 3.4 Actions and the restart policy

`xinit watch` (timer, every minute by default):
1. Takes `flock /run/xinit/<instance>/lock`. If another run holds it, it exits.
2. Runs the checks. Those marked `ACT_ON` count (default `process http oom`).
3. Updates the count of failed runs in the state dir.
4. If a check that counts has been `crit` for `RESTART_AFTER` consecutive runs (default 3), and
   there is no maintenance and no cooldown, it does:
   1. remember the restart, so that a run that dies halfway does not restart again and again;
   2. build a report **before** restarting, since its thread dumps must be taken while XWiki
      hangs;
   3. write the notification in the system log;
   4. `systemctl restart <UNIT>` (or `RESTART_CMD`);
   5. mail the notification, which says how the restart went;
   6. enter `COOLDOWN` (default 15 min, the old `MAINTENANCE_TIME`).
5. After `MAX_RESTARTS` restarts within `MAX_RESTARTS_WINDOW`, it stops restarting and sends one
   escalation ("flapping"), until a run finds XWiki healthy.

A `warn` or an `unknown` never counts. The reference is [acting.md](acting.md).

Container mode never restarts. `xinit check --health` exits 0 or 1 for `HEALTHCHECK` or a probe;
the orchestrator owns restarts.

**Maintenance** has an expiry: `xinit maint on [--for 2h] [--reason …]`, `off`, `status`. The
expiry epoch is stored in the state directory, so a forgotten maintenance ends by itself. Without
`--for` it lasts `MAINT_DURATION` (2 hours). The reference is [acting.md](acting.md).

**Warm-up** (XINIT-14) is `xinit-warmup@<instance>.service`. It is ordered after the servlet unit
and `PartOf` it. It requests `WARMUP_URLS`, one URL per subwiki, without blocking the servlet
unit's start.

### 3.5 Diagnostics report

`xinit report` writes `/var/lib/xinit/<instance>/reports/report-<time>.tar.gz`, or the file of
`--output`. The file is mode 0600, and only the last `REPORT_KEEP` reports are kept. `xinit watch`
builds one before a restart. It contains:
- the layout, and the configuration of xinit;
- the check results;
- thread dumps, 3 times, 5 s apart: with `jattach` or `jcmd` when one is installed and may ask
  the JVM, else with `kill -3` and the journal or the log file (the packages bring a JRE);
- the last lines of the journal, or of the log file;
- the sockets (`ss -tan`), counted per port;
- the activity of the database (`pg_stat_activity` / `SHOW FULL PROCESSLIST`), with the query
  text optional;
- disk usage, and the load and memory of the host;
- the JVM's command line, with the values that look like secrets replaced.

The summary names a deadlock, the URLs most request threads are on, and the threads that used
the most CPU between two dumps, from the `cpu=` time HotSpot prints for each thread. XWiki's own
configuration files are not copied, and the secrets xinit can read are replaced wherever they
show. The reference is [reporting.md](reporting.md).

A mail carries the summary (lines of 900 characters at most) plus the archive when it is small
enough. It is sent by `curl` over SMTP, since the periodic job may gain no privilege and the
`sendmail` of a mail server needs one. A webhook gets the same as JSON, or as a short text for a chat, without
the archive: its URL is a secret, read from a credentials file. The reference is
[notifications.md](notifications.md).

### 3.6 systemd integration (`xinit setup`)

`xinit setup` generates, and `xinit setup --undo` removes (reference: [acting.md](acting.md)):
- `/etc/systemd/system/<UNIT>.d/50-xinit.conf`:
  - `Restart=on-failure`, `RestartSec=10`;
  - `ExecStopPost=`, which starts `xinit-notify@<instance>.service` the moment the unit stops
    for another reason than being asked to (no polling delay). `OnFailure=` would not do: with
    `Restart=`, a unit only enters the failed state once systemd gives up restarting it;
  - `ExecStartPost=`, which starts the warm-up after each start;
  - optional JVM options, in `JDK_JAVA_OPTIONS`, with `%` escaped.
- `xinit-watch@<instance>.timer` / `.service`: a `Type=oneshot` service that runs as the `xinit`
  user with hardening (`ProtectSystem=strict`, `StateDirectory=`, `RuntimeDirectory=`). It gets
  the groups it needs to read the journal and the installation's files.
- `xinit-act@<instance>.path` / `.service`: the `xinit` user asks for an action by creating a
  request file in `/run/xinit/<instance>/`. The path unit then starts a root service that can do
  two fixed things only: restart `<UNIT>`, and take a thread dump of its JVM. So xinit runs
  without root, polkit or sudo (XINIT-15).
- `xinit-notify@<instance>.service` and `xinit-warmup@<instance>.service`.
- The credentials file of the db check, owned by `xinit`. `LoadCredential=` would keep it from
  the `xinit` user outside the service, but it does not work in every container.
- A manifest of what was written, in `/etc/xinit/setup/`, which only root writes.

Containers have no systemd: there xinit only checks, and the orchestrator restarts (Phase 4).

### 3.7 Configuration

```
/etc/xinit/xinit.conf               # global + default instance, KEY=value, parsed (not sourced)
/etc/xinit/instances/<name>.conf    # per instance
/etc/xinit/credentials/<name>.*     # 0600: db.cnf / .pgpass / http.netrc — or systemd credentials
```

- A value is taken literally: nothing in it is expanded. A malformed line stops xinit with the
  file and line.
- Layers: defaults < `xinit.conf` < `instances/<name>.conf` < `XINIT_<KEY>` environment variables
  < `-o KEY=value`. `etc/xinit.conf.example` documents every key, and a unit test keeps it in sync
  with the code.
- Unknown keys are reported as warnings, so typos are caught.
- `xinit config check` validates the configuration.
- `xinit config migrate /etc/xinit/xinit.cfg` translates 1.3 keys: `CHECK_HTTP_URL`→`BASE_URL`,
  `EXPECT_HTTP_RESPONSE_CODE`→`HTTP_EXPECT`, `MAIL`, `MAINTENANCE_TIME`→`COOLDOWN`, and so on.
- `MEM_START`/`MEM_MAX`/`MAX_PERM_SIZE` are reported as obsolete, with a hint.

### 3.8 Output and integrations

`--format text|json|nagios|prom`.
- `nagios` replaces `nagios-info`, following the plugin exit-code convention.
- `prom` prints `xinit_check_status{xinit_instance,check}` and the metrics. `xinit watch` writes
  them to the node_exporter textfile directory, when `PROM_TEXTFILE_DIR` is set. The reference
  is [metrics.md](metrics.md).

## 4. Repository layout (target)

```
bin/xinit
lib/xinit/{core,layout,actions,report}.sh  lib/xinit/{profiles,checks,notify}/*.sh
share/xinit/sql/{sanity-pg,sanity-my}.sql
systemd/{xinit-watch@.service,xinit-watch@.timer,xinit-notify@.service,xinit-warmup@.service}
etc/xinit.conf.example
container/Dockerfile  container/examples/{xwiki-health.Dockerfile,compose.yaml,k8s.yaml}
tests/unit/*.bats  tests/integration/*.bats  tests/env/   tests/fixtures/
docs/
Makefile   (install with PREFIX/DESTDIR, lint, test)
```

The Maven build (`pom.xml`, `Jenkinsfile`) stays: XWiki's CI and release process use it. Its
assembly then packages the tree above.

## 5. Reused from the rework branch

The idea of putting the systemd configuration in a drop-in, auto-expiring maintenance, appending
JVM agents and their `ReadWritePaths`, the `ss` port helper, wrapping long mail lines (`fold`),
`sanitycheck-pg.sql`, and a curl argument array run with `LC_ALL=C`.

**Not reused:**
- `dpkg -l | grep` detection (it uses the wrong package names);
- `pgrep` PID fallbacks;
- xinit's own `xwiki.service` (it collides with the xjetty unit);
- `CATALINA_PID`;
- hardening on by default;
- passwords in argv;
- reports in `/var/tmp`;
- `update.sh`.

## 6. Decisions

Settled with the project lead:
1. **Supported distributions:** Debian 12 and 13 and Ubuntu 26.04, tested in CI. On Debian 12, only
   the LTS: XWiki 18 needs Java 21. **Tomcat 9 is not supported**: XWiki stopped packaging for it
   at 16.10, and none of these distributions ships it. Older instances keep running xinit 1.3 until
   they are upgraded, so 2.0 needs no compatibility with them. The RHEL 9 family is supported
   through the `war` profile with a tarball Tomcat, tested in Phase 6.
2. **Jabber/XMPP notifications are dropped.** The generic webhook replaces them.
3. **OpenOffice/LibreOffice management is dropped.** XWiki starts and stops its own office server,
   and the 1.3 checks are no longer used.
4. **Spam detection is dropped.** An XWiki extension does the same job inside the wiki.

## 7. Service hardening

Hardening the XWiki service is a goal in its own right. It has its own phase,
[Phase 5](phases/phase-5-security.md). In short:
- `xinit setup` can write a hardening drop-in for the servlet unit, choosing one of several levels.
- Each level is measured with `systemd-analyze security`, then tested twice: by a functional suite
  (XWiki still works) and by an attack suite (what a script running inside XWiki can no longer do).
- The strictest level only allows the JVM to be executed. That needs the service to start `java`
  directly, without the packages' shell wrappers.
