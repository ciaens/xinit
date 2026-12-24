# xinit and XWiki in containers

XWiki in a container has no systemd: what runs the container starts it again. xinit then tells
whether XWiki is healthy, and that runtime acts. How xinit finds XWiki there is in
[checks.md](checks.md#in-a-container).

What exists: the health check of the container of XWiki; the report, from that container or
from another one; and xinit in a container of its own beside XWiki, a sidecar, which checks
XWiki every minute, tells when it fails, and restarts it if asked to, with an example for
compose. For Kubernetes there is an example manifest, which no test runs: it is a start, not
something xinit supports yet.

## The health check

```bash
xinit check --health                # exit 0: healthy, exit 1: unhealthy
```

```bash
xinit check --health --format json  # with the member "health"
```

- **The checks** are those of `ACT_ON` that `CHECKS` has: `process`, `http` and `oom` by default.
  The others would not change the answer, and do not run.
- **Unhealthy** means that one of them is `crit`: what makes `xinit watch` count a failure on a
  host. A `warn` or an `unknown` is healthy.
- **XWiki that starts is healthy**: a JVM younger than `STARTUP_GRACE` (5 minutes) that does not
  answer yet is a `warn`, and so is XWiki that initializes or waits in its Distribution Wizard.
  So this is a liveness check, not a readiness check: "healthy" does not say that XWiki serves
  pages yet.
- **During a maintenance** (`xinit maint on`, in the same container) a failure is told and the
  answer is healthy, as `xinit watch` restarts nothing then. A maintenance that cannot be read
  is taken for one.
- **Nothing is written**, as with every `xinit check`.
- **It takes no check and no other format.** Set `ACT_ON` to change what counts.
- **Another exit code** (3, 64) is an error of xinit itself: a check that does not exist in
  `ACT_ON`, an option it does not know. A runtime reads it as unhealthy.

The member `health` of the JSON output:

| Field | Content |
|---|---|
| `healthy` | `true` or `false` |
| `reason` | `healthy`; `failed`; `unknown`, when a check could not tell and none failed; `maintenance` or `maintenance-unknown`, when a check failed during one; `no-check`, when no check counts |
| `failed` | the names of the checks that are `crit` |
| `message` | the same in words |

### In the image of XWiki

[`container/examples/xwiki-health.Dockerfile`](../container/examples/xwiki-health.Dockerfile)
adds xinit and a `HEALTHCHECK` to the official image, which has none:

```bash
docker build -f container/examples/xwiki-health.Dockerfile -t xwiki-health .
```

- xinit needs nothing more than the image has, and no configuration: it finds XWiki, its URL
  and its log.
- A setting is a variable of the container: `XINIT_ACT_ON`, `XINIT_STARTUP_GRACE`...
- **The time a check takes** is the one a page takes to answer, `HTTP_TIMEOUT` at most. The
  image sets it to 10 seconds, under the 30 seconds Docker gives a health check.
- With the defaults of the image, Docker says `unhealthy` after three failed checks in a row:
  between one and two minutes after XWiki stopped answering.
- `docker inspect` keeps what the last checks printed.
- **Docker and compose restart nothing on `unhealthy`.** Kubernetes restarts a container whose
  liveness probe fails; with Docker something else has to act on the status.

Verified with the official image `xwiki:lts-postgres-tomcat` (XWiki 17.10.16): the container is
`healthy` from its first check while XWiki starts, `unhealthy` after three checks on a JVM
stopped with `docker kill -s STOP`, and `healthy` again once it runs.

## The report

`xinit report` ([reporting.md](reporting.md)) works in a container. What it holds depends on
where xinit runs:

| Section | In the container of XWiki | In a sidecar that shares its PID namespace |
|---|---|---|
| the checks, the JVM, the log of XWiki | yes | yes |
| thread dumps | when `jattach` or a JDK is added to the image; else the JVM is asked with a signal, and the dumps are in the output of the container | yes, with `jattach` |
| disk | yes | yes, with the permanent directory of XWiki read through its JVM |
| sockets | when `ss` is added to the image | only when the two containers share their network, as in a pod |
| database | when a client of the database and a credentials file are added | when the image is built with a client, and with a credentials file |

## xinit beside XWiki

### The image of xinit

[`container/Dockerfile`](../container/Dockerfile) is xinit in an image of its own: Alpine with
`bash`, `curl`, `ps`, `jattach` and the GNU tools xinit is tested with.

```bash
docker build -f container/Dockerfile -t xinit .
```

- **It weighs 11 MB to pull**, 26 MB once unpacked: Alpine is 9 of these, `curl` with its TLS
  library 8. Docker shows the sum of the two, 37 MB, when it stores its images with containerd.
- **It has no client of a database**: the two weigh more than all the rest (PostgreSQL 3 MB,
  MariaDB 36 MB). Without one the db check tells whether the port answers, and the report has
  no database section. To add them:
  ```bash
  docker build -f container/Dockerfile --build-arg DB_CLIENTS=postgresql17-client -t xinit .
  ```
- **It is published nowhere yet**: build it from the sources.
- **The sidecar runs as the user of the JVM**, root with the official image: the kernel then
  lets it read the files of XWiki through `/proc/<pid>/root`, and `jattach` ask the JVM. It
  needs no added capability.
- **It needs the time zone of XWiki**: the dates of the log file are read in the time zone of
  xinit. Both images use UTC: when `TZ` is set for XWiki, set the same for xinit, or the oom
  check takes an old error for a new one.
- **Its settings are variables of the container**: `XINIT_BASE_URL`, the URL of XWiki, since
  `localhost` is not XWiki there, and `XINIT_PROFILE=container`, with which xinit also checks
  an XWiki whose JVM is gone.
- A thread dump taken with `jattach` makes the JVM open a socket in its own `/tmp`.

### The PID namespace

xinit sees the JVM of XWiki, and its files, when both are in the same PID namespace. Who holds
that namespace matters: **a container is killed when the PID namespace it joined goes**, and
Docker does not start it again.

| The namespace is the one of | What happens |
|---|---|
| XWiki | xinit is killed each time XWiki stops, and stays stopped. The JVM is the first process of the namespace: `SIGKILL` from xinit does nothing to it. |
| xinit | XWiki is killed, without the time to stop, each time xinit stops: also for a new image of xinit. It stays stopped. |
| a third container that does nothing | XWiki and xinit stop, start and are replaced without each other. The JVM is not the first process: xinit can end it. |

The compose example uses the third: a container that sleeps, as the pause container of a pod
of Kubernetes. After a restart of Docker, the three come back in the right order.

**The two containers trust each other.** What lets xinit read the files of XWiki lets XWiki
read those of xinit: with one PID namespace and one user, each side reaches the files and the
environment of the other through `/proc`, and can signal its processes. A sidecar that shares
the PID namespace is no barrier against an XWiki that was taken over: what xinit holds there,
the credentials of the notifications and its reports, is then within reach. A sidecar that
shares nothing keeps them apart, and only checks what the network shows.

### `xinit run`

```bash
xinit run             # xinit watch, again and again, until SIGTERM
```

`xinit run` stands for the systemd timer of a host: it runs [`xinit watch`](acting.md#watch)
every `RUN_INTERVAL` (a minute), each time as a process of its own.

- **What a run records goes to the error output**, which is the log of the container
  (`docker compose logs xinit`): each failed run, each notification, the report that was
  stored, the first healthy run after failures. A healthy run says nothing.
- **A run that fails does not end the loop**: the log says with which status it ended.
- **A run that does not end in 15 minutes is stopped**, as systemd does on a host, and the log
  says so. A run that nothing can stop, on a volume that no longer answers, keeps its lock:
  the next runs say that it is held.
- **It stops with `SIGTERM`**, once the run in progress has ended: a run that makes a report
  can take a minute or two, so give the container that time (`stop_grace_period`).
- **Its state has to be kept**: `/var/lib/xinit` is a volume. It holds the count of the failed
  runs, the maintenance and the reports.
- **A maintenance** is set in that container: `docker compose exec xinit xinit maint on`.
- `--count N` ends after N runs, with the status of the last: for a test.
- The mail and the webhook are set as on a host: see [notifications.md](notifications.md).

### When XWiki fails

A check of `ACT_ON` that is `crit` for `RESTART_AFTER` runs in a row is a failure, as on a
host. What xinit then does is a setting:

| `CONTAINER_RESTART` | What `xinit watch` does |
|---|---|
| `no` (the default) | It stores a report and tells that XWiki fails, once, until a run finds XWiki healthy: the notification `failing`. It does nothing to XWiki. |
| `signal` | It stores a report, then stops the JVM: `SIGTERM` and `SIGCONT`, then `SIGKILL` if the JVM is still there a minute later. The container of XWiki ends with its JVM, and **what runs it starts it again**: `restart: unless-stopped` with compose. |

- **xinit starts nothing.** Without a restart policy, XWiki stays stopped after `signal`.
- `COOLDOWN` and `MAX_RESTARTS` hold as on a host.
- `RESTART_CMD`, when set, is run in place of the signal.
- **An XWiki whose container is stopped** has no JVM to stop: with `signal` the notification
  says that the restart failed. When its name no longer resolves, the http check cannot tell,
  and xinit says that XWiki is no longer watched (`cannot-check`). Set a maintenance before
  stopping XWiki on purpose.
- **`docker kill`, with any signal, makes Docker forget the restart policy** of a container
  until it is started again: to try this out, freeze the JVM from inside the namespace
  (`docker compose exec xinit kill -STOP <pid>`).

### The compose example

[`container/examples/compose.yaml`](../container/examples/compose.yaml): XWiki, PostgreSQL,
xinit, and the container that holds their PID namespace.

```bash
DB_PASSWORD=... docker compose -f container/examples/compose.yaml up -d
```

```bash
docker compose -f container/examples/compose.yaml logs xinit
```

```bash
docker compose -f container/examples/compose.yaml exec xinit xinit check
```

- The first start builds the image of xinit from the sources.
- xinit restarts nothing until `XINIT_CONTAINER_RESTART: signal` is uncommented.
- A new image of xinit replaces its container only: XWiki goes on.

Verified with the official image `xwiki:lts-postgres-tomcat`, with a run every 10 seconds and
`RESTART_AFTER=2`: 54 seconds after its JVM was frozen, xinit had stored a report with the
log and stopped the JVM, Docker had started XWiki again, and xinit found it healthy once it
answered. Without the setting, the same freeze gave one notification and one report, and
XWiki was left as it was.

### Kubernetes

[`container/examples/k8s.yaml`](../container/examples/k8s.yaml) is a StatefulSet for XWiki with
xinit, and its Service. **It is an example to start from: no test runs it, and it was never
run on a cluster.**

- **The liveness probe of XWiki is `xinit check --health`.** An init container copies xinit
  into a volume that the container of XWiki mounts: the official image has all xinit needs.
- **xinit runs beside, in the same pod** (`shareProcessNamespace: true`), with `xinit run`: it
  tells that XWiki fails, with a report, and restarts nothing. Kubernetes restarts the
  container when the probe has failed five times, two minutes after xinit made its report.
- **A maintenance** set in the container of xinit is read by the probe, through the volume of
  the state of xinit.
- **The readiness probe is not xinit**: the REST API of XWiki answers.
- Not in the example: the database, the way in from outside, and an image of xinit, which is
  published nowhere.

What was checked: the manifest is valid for the schemas of Kubernetes 1.34 (kubeconform, strict),
and the API server of k3s 1.34 accepts it in a dry run. The same layout made by hand with
Docker (a shared PID namespace and network, xinit copied into the official image) gave a
healthy probe, an unhealthy one 10 seconds after the JVM was frozen, a healthy one during a
maintenance set beside, and a report with three thread dumps and the sockets of XWiki. What
Kubernetes itself does with it was not.

### By hand

A sidecar for one report, without compose: here XWiki joins the namespace of the sidecar,
which is enough for a try.

```bash
docker run -d --name xinit --init --network wiki -e XINIT_BASE_URL=http://xwiki:8080 \
  --entrypoint sleep xinit infinity
```

```bash
docker run -d --name xwiki --network wiki --pid container:xinit -e DB_HOST=db ... xwiki:lts-postgres-tomcat
```

```bash
docker exec xinit xinit report --output /tmp/report.tar.gz
```

Verified with the official image `xwiki:lts-postgres-tomcat`: the report of the sidecar holds
three thread dumps and the log of XWiki, and the JVM got no signal.
