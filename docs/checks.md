# `xinit layout` and `xinit check`

Both commands only read. They work with every file system read-only, and need no configuration
when XWiki comes from the Debian packages.

```bash
xinit layout                      # how the installation was detected
```

```bash
xinit check                       # run every check
```

```bash
xinit check --format nagios       # as a Nagios / Icinga plugin
```

```bash
xinit check --format prom         # in the text format of Prometheus
```

```bash
xinit check --health              # exit 0 or 1, as the health check of a container
```

```bash
xinit check http rest             # only these checks
```

The configuration keys are documented in [`etc/xinit.conf.example`](../etc/xinit.conf.example).

## Layout

`xinit layout [--format text|json]` prints each key with its source:
- `config`: set in the configuration, in the environment or with `-o`;
- `detected`: read from the installation's own files;
- `default`: derived from another key;
- `unknown`: could not be determined.

| Key | Debian Tomcat | Debian xjetty | WAR |
|---|---|---|---|
| `PROFILE` | `debian-tomcat`, when `xwiki-tomcatN-common` is installed | `debian-xjetty`, when `xwiki-xjetty-common` is installed | `war`, when `UNIT` or `WEBAPP_DIR` is configured |
| `UNIT` | `tomcatN.service` | `xwiki.service` | **to configure** |
| `WEBAPP_DIR` | `/usr/lib/xwiki` | `/usr/lib/xwiki` | **to configure** |
| `CONFIG_DIR` | `/etc/xwiki` | `/etc/xwiki` | `WEBAPP_DIR/WEB-INF` |
| `BASE_URL` | port, and `address` if any, of the first plain HTTP `<Connector>` of `server.xml`; path from the name of the context file whose `docBase` is the webapp | port from `-p` in `ExecStart`, else `JETTY_PORT`, else 8080; path `/xwiki` | **to configure** |
| `PERMDIR` | `environment.permanentDirectory` in `CONFIG_DIR/xwiki.properties` | same | same |
| `DB_TYPE`, `DB_HOST`, `DB_PORT`, `DB_NAME`, `DB_USER` | the active `connection.url` and `connection.username` of `CONFIG_DIR/hibernate.cfg.xml` | same | same |
| `VERSION` | `WEBAPP_DIR/META-INF/extension.xed` | same | same |
| `LOG_SOURCE` | `journal:<UNIT>` | same | same |
| `JVM_PID` | the unit's main process when it is `java`, else the PID in `PID_FILE` | same | same |

The exit code is 0 when `PROFILE`, `UNIT`, `WEBAPP_DIR`, `CONFIG_DIR` and `BASE_URL` are known.
Otherwise it is 3, and the error message names what to configure.

### In a container

The profile `container` is XWiki as its official image runs it: no systemd, so no `UNIT`, and
whatever runs the container restarts it. It is detected where systemd does not run and no
`UNIT` is configured. What is known depends on where xinit runs:

| Key | In the container of XWiki | In a sidecar that shares its PID namespace | In a sidecar that shares nothing |
|---|---|---|---|
| `PROFILE` | detected | detected | **to configure** (`XINIT_PROFILE=container`) |
| `JVM_PID` | the first `java` process | the `java` process that has XWiki behind `/proc/<pid>/root` | unknown |
| `WEBAPP_DIR` | the directory of `/usr/local/tomcat/webapps` that holds `WEB-INF/xwiki.properties`, or the configured one | the same, behind `/proc/<pid>/root` | unknown |
| `BASE_URL` | the first plain HTTP `<Connector>` of `/usr/local/tomcat/conf/server.xml`, and the context named after the directory (none for `ROOT`) | **to configure**: `localhost` is another container there | **to configure** |
| `PERMDIR`, `DB_*`, `VERSION` | as everywhere, from the files of XWiki | the same, behind `/proc/<pid>/root` | `DB_*` to configure; the others unknown |
| `LOG_SOURCE` | `file:<PERMDIR>/logs/xwiki.log`, when the image writes that file | the same | unknown |

- The exit code is 0 when `PROFILE` and `BASE_URL` are known.
- A configuration key `KEY` is also read from the variable `XINIT_KEY` of the environment, which
  is how a container is usually configured.
- A sidecar reads the files of XWiki through `/proc/<pid>/root`, which the kernel opens to the
  user of the JVM only: root, with the official image. No added capability is needed.
- A sidecar that shares nothing runs the checks that the network answers: set
  `CHECKS="http rest db"`. The others are `unknown`, and say why. For `xinit watch` there, set
  `ACT_ON=http` too: it also runs the checks of `ACT_ON`, and is never healthy with one that
  cannot tell.

A user who may not read `server.xml` or `hibernate.cfg.xml` gets `unknown` for the keys read from
them. Set those keys in the configuration.

## Results

A check gives one result:

| Field | Content |
|---|---|
| `check` | the name of the check |
| `status` | `ok`, `warn`, `crit` or `unknown` |
| `reason` | a short word that says why. Programs should test this, not the message. |
| `message` | a sentence for people |
| `metrics` | numbers. A name ends with its unit: `time_seconds`, `free_percent`, `free_bytes`. |

| Status | Exit code | Meaning |
|---|---|---|
| `ok` | 0 | the check passed |
| `warn` | 1 | needs attention, but XWiki is serving or is about to |
| `crit` | 2 | XWiki is not serving, or will not for long |
| `unknown` | 3 | the check could not tell |

The overall status, and the exit code of `xinit check`, is the worst one, in this order: `crit`,
`warn`, `unknown`, `ok`. A check that cannot tell never hides a failure. An error in the command
line is exit code 64.

Formats:
- `text`: one line per check, then the overall status.
- `json`: `{"instance", "status", "results": [{"check", "status", "reason", "message", "metrics"}]}`.
- `nagios`: `XINIT <OK|WARNING|CRITICAL|UNKNOWN> - <what is wrong> | <performance data>`, then one
  line per check.
- `prom`: the statuses as numbers and the metrics, in the text format of Prometheus:
  see [metrics.md](metrics.md).

## Health

`xinit check --health` answers what only reads an exit code, as the health check of a
container: 0 for healthy, 1 for unhealthy. It runs the checks of `ACT_ON`, and XWiki is
unhealthy when one of them is `crit` outside a maintenance. It is described in
[containers.md](containers.md#the-health-check), and works on a host too.

## Checks

### process

The unit is running, and its main process is a JVM.

| Status | Reason | When |
|---|---|---|
| ok | `running` | the unit is active |
| warn | `starting`, `stopping` | the unit is changing state |
| crit | `stopped`, `failed` | the unit is inactive or failed; or `PID_FILE` is set and no JVM has its PID |
| unknown | `no-unit` | the unit does not exist; or there is no systemd and no `PID_FILE` |
| unknown | `no-jvm` | in a container, no JVM of XWiki is in sight: XWiki is stopped, or xinit runs in a container that does not share its PID namespace |
| unknown | `state` | any other unit state |

Metrics: `uptime_seconds` of the JVM, `restarts` by systemd.

A JVM that is frozen is still `running`: only the http check sees that it does not answer.

### http

`BASE_URL` + `HTTP_PATH` answers one of the `HTTP_EXPECT` codes. Redirects are not followed, and
the `~/.curlrc` of the user running xinit is not read.

| Status | Reason | When |
|---|---|---|
| ok | `ok` | an expected code, in less than `HTTP_SLOW` seconds |
| warn | `slow` | an expected code, in `HTTP_SLOW` seconds or more |
| warn | `initializing` | HTTP 202: XWiki answers this to every request until it has started |
| warn | `starting` | connection refused or no answer, from a JVM younger than `STARTUP_GRACE` |
| warn | `wizard` | a redirect to the Distribution Wizard: an administrator has to finish it |
| crit | `refused` | connection refused |
| crit | `timeout` | no answer within `HTTP_TIMEOUT` seconds |
| crit | `status` | another status code |
| crit | `redirect` | another redirect, for example to the login page of a wiki that guests cannot view |
| crit | `error` | any other failure of the request, such as a TLS error |
| unknown | `dns` | the host name does not resolve: not a fault of XWiki |
| unknown | `no-url`, `no-curl`, `bad-config` | `BASE_URL` is not known; curl is not installed; `HTTP_SLOW` or `HTTP_TIMEOUT` is not a number |

Metrics: `code`, `time_seconds`.

For a wiki that guests cannot view, give a login in a netrc file (`HTTP_NETRC`), or accept the
redirect with `HTTP_EXPECT=200 302`.

### rest

`BASE_URL/rest/` answers as XWiki's REST API. Failures have the same reasons as http, plus:

| Status | Reason | When |
|---|---|---|
| warn | `restart-pending` | the running version is not the installed one: XWiki was upgraded and not restarted |
| crit | `not-rest` | the answer is not the REST API's |

A fresh installation answers the REST API before the Distribution Wizard is finished, so this
check does not see the wizard. The http check does.

### oom

The log of XWiki, over the last `OOM_WINDOW` seconds: the journal of the unit, or a file with
`LOG_SOURCE=file:/path`.

| Status | Reason | When |
|---|---|---|
| ok | `ok` | nothing found |
| crit | `heap` | `java.lang.OutOfMemoryError` since the JVM started, in a line the JVM wrote itself or as the cause in a stack trace: at the start of the line. The words inside a message XWiki logged do not count. That JVM is unreliable until it is restarted. Without a running JVM, the errors of the last one count: since the unit last started. |
| warn | `kernel` | the kernel's OOM killer killed a process of the unit's control group. The memory settings need attention, which a restart does not give. On cgroup v1, systemd has usually restarted XWiki by then. On cgroup v2, systemd ends the unit with the result `oom-kill` and starts it again only if its `Restart=` is `on-failure` or `always`, which the units of the packages are not: the process check then says `failed`, and `xinit setup` makes systemd start it again. |
| unknown | `no-access` | the user may not read the journal (group `systemd-journal`), or the log file |
| unknown | `no-journal`, `bad-config` | `LOG_SOURCE` is neither the journal nor a file; it names a file without its full path; `OOM_WINDOW` is not a number |

Metrics: `heap_errors`, `kernel_kills`.

In a log file:
- The end of the file is read, 16 MiB at most. It has to be a file: a link is not followed.
- **Root reads it as who decides what is at its path.** On a host that is root when the
  directory of the file and each one above are root's, and nobody else can write in them; it
  is the one other user who owns the directory or one above it, as the user of Tomcat, and
  root then reads the file as that user. With two such users, or when others can write in a
  directory of root, root reads nothing, and the check is `unknown`, `no-access`: so for a
  directory of root in the `/var/log` of Ubuntu, which the group `syslog` can write in. A
  link in the path is followed when root alone can change it, and a path with `..` is not
  read. In a container only the directory of the file counts. A user who is not root, as the
  periodic job, reads what that user may read.
- The time of an error is the date at the start of the last line XWiki logged before it
  (`2026-12-23 15:11:25,516`), read in the time zone of xinit: the JVM has to use the same one.
  What comes before the first dated line is left out.
- The file holds what XWiki logs. What the JVM prints itself goes to its output: with the
  official image that is the output of the container, which xinit cannot read. An error that
  only the JVM told is not seen there.
- The kernel and systemd tell of a kill in the journal, wherever XWiki logs: it is read when
  there is a unit. In a container nothing tells of one, and `kernel_kills` has no sample.

### db

The database of `hibernate.cfg.xml` is reachable. xinit never uses the password of that file.

| Status | Reason | When |
|---|---|---|
| ok | `ok` | a login and `SELECT 1` succeeded, with the credentials file |
| ok | `port-only` | the port accepts connections, and the login is not checked: there is no credentials file, or no client for this database, or the database or user name has characters a client could misread |
| ok | `embedded` | HSQLDB, H2 or Derby: nothing to reach |
| crit | `refused`, `timeout`, `error` | the port does not accept connections, or the server refuses the one of the login because it is down, stopping or starting |
| crit | `login-failed` | the login or the query failed |
| unknown | `dns` | the host name does not resolve |
| unknown | `no-db`, `bad-config` | the database is not known; `DB_TIMEOUT` or `DB_PORT` is not a number |

The credentials file is described in `etc/xinit.conf.example` (`DB_CREDENTIALS`). The password is
given to `psql` through `PGPASSFILE` and to `mariadb` / `mysql` through `--defaults-file`, never
on a command line.

### disk

Free space and free inodes of the file system of `PERMDIR`.

| Status | Reason | When |
|---|---|---|
| ok | `ok` | both above `DISK_WARN` percent |
| warn, crit | `low` | one is below `DISK_WARN`, or below `DISK_CRIT` |
| unknown | `no-permdir`, `no-dir`, `df-failed`, `bad-config` | the directory is not known or missing; `df` failed; a threshold is not a percentage |

Metrics: `free_percent`, `free_bytes`, `inodes_free_percent`.
