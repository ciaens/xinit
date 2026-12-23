# xinit and XWiki in containers

XWiki in a container has no systemd: what runs the container starts it again. xinit then tells
whether XWiki is healthy, and that runtime acts. How xinit finds XWiki there is in
[checks.md](checks.md#in-a-container).

What exists is the health check of the container of XWiki. The sidecar, its image and the
examples for compose and Kubernetes are not written yet.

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
