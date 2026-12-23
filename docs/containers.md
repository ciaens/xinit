# xinit and XWiki in containers

XWiki in a container has no systemd: what runs the container starts it again. xinit then tells
whether XWiki is healthy, and that runtime acts. How xinit finds XWiki there is in
[checks.md](checks.md#in-a-container).

What exists: the health check of the container of XWiki, and the report, from that container
or from another one. Running xinit every minute in a sidecar, and the examples for compose and
Kubernetes, are not written yet.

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
| database | when a client of the database and a credentials file are added | with a credentials file |

### The image of xinit

[`container/Dockerfile`](../container/Dockerfile) is xinit in an image of its own, for a
sidecar: Debian with `curl`, `ps`, `jattach` and the clients of PostgreSQL and MariaDB.

```bash
docker build -f container/Dockerfile -t xinit .
```

- **XWiki joins the PID namespace of the sidecar**, not the other way: a container that joins
  the namespace of XWiki is killed each time XWiki stops. The sidecar needs a first process that
  stays, as `docker run --init` gives.
- **The sidecar runs as the user of the JVM**, root with the official image: the kernel then
  lets it read the files of XWiki through `/proc/<pid>/root`, and `jattach` ask the JVM. It
  needs no added capability.
- **Its one setting is the URL of XWiki**, `XINIT_BASE_URL`: `localhost` is not XWiki there.
- A thread dump taken with `jattach` makes the JVM open a socket in its own `/tmp`.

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
