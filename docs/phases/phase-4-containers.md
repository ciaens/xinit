# Phase 4 — Containers

Goal: xinit is the health check and diagnostics tool for XWiki in Docker or Kubernetes, without
fighting the orchestrator.

## Modes

| Mode | Where xinit runs | Checks | Diagnostics | Restart |
|---|---|---|---|---|
| in-container | inside the official `xwiki` image, in a layer added to it | process, http, rest, oom, disk, db | thread dumps when `jattach` or `jcmd` is added too | never: `xinit check --health` gives the exit code, and what runs the container restarts it |
| sidecar, shared PID namespace | its own small image (`container/Dockerfile`); XWiki and xinit join the PID namespace of a third container (compose `pid: "service:pidns"`, k8s `shareProcessNamespace: true`) | all of the above | thread dumps with `jattach`, as the user of the JVM | never by default; with compose, on request, by stopping the JVM, which Docker starts again |
| sidecar, network only | its own image, nothing shared | http, rest, db | what the network shows | never |

## Verified on the official image

On `xwiki:lts-postgres-tomcat` (XWiki 17.10.16, Ubuntu 26.04), before any code:
- **It defines no `HEALTHCHECK`.** The JVM runs as root and is the first process of the
  container.
- **It has** bash 5.3, mawk, curl, perl and `ps`, and a Java 25 JRE: no `jcmd`, no client of
  the database, no `ss`.
- **XWiki logs** to the output of the container, and to
  `/usr/local/xwiki/data/logs/xwiki.log`, which the image rotates itself. What the JVM prints
  itself is in the output of the container only.
- **A thread dump asked with `kill -3`** goes to the output of the container: xinit cannot
  read it back.
- **`jattach`** (a package of Debian 13 and of Alpine, under 50 kB) gets a thread dump from that JRE, with the
  `cpu=` and `nid=` of each thread. From a sidecar that shares the PID namespace it works as
  root with the default capabilities, and not as another user.
- **A sidecar reads the files of XWiki** through `/proc/<pid>/root`, under the same conditions.
  `df` gives the right numbers for a volume read that way.
- **Who holds the PID namespace matters.** A container is killed when the namespace it joined
  goes, and Docker does not start it again. A sidecar in the namespace of XWiki dies with each
  stop of XWiki; XWiki in the namespace of the sidecar is killed, with no time to stop, when
  the sidecar stops or gets a new image. A third container that only sleeps holds it for both,
  as the pause container of a pod of Kubernetes does.
- **In a shared namespace, `SIGTERM` stops the JVM**, and the restart policy of Docker starts
  the container again. `SIGKILL` and `SIGSTOP` do nothing to the first process of a namespace
  when they come from inside it.
- **Docker and compose mark a container unhealthy and restart nothing.** Kubernetes restarts on
  a liveness probe.

## Decisions

Taken with the project lead before the work started:
- **A profile `container`**, detected where systemd does not run. It has no unit. A sidecar is
  told the URL of XWiki, and reads its files through the JVM it sees.
- **`LOG_SOURCE=file:PATH`**: the oom check and the report read a log file. It serves the WAR
  installs that log to a file too.
- **`xinit check --health`** exits 0 or 1: 1 only when a check of `ACT_ON` is `crit`. A starting
  XWiki is healthy. It writes nothing.
- **Thread dumps** with `jcmd` or `jattach` when one is there and xinit runs as the user of the
  JVM. Else `kill -3`, and the report says that the dumps are in the output of the container.
- **`xinit run`** runs `xinit watch` every minute, where no systemd timer does.
- **The restart with compose is a setting, off by default**: the sidecar sends `SIGTERM` to the
  JVM, and the restart policy of Docker does the rest. Kubernetes has its liveness probe.
- **No `xinit serve`** (an HTTP endpoint for probes and metrics) in this phase: it needs
  another tool and a listening port, and exec probes cover the in-container case.
- **The Kubernetes example is validated against its schema only**, by hand: no cluster runs in
  the tests, and Kubernetes is not supported yet.
- **XINIT-7 comes here**: on a host, `xinit setup` installs a logrotate snippet when XWiki logs
  to a file. Nothing in containers: the official image rotates its own log.
- **The tests use the official image as it is**, not provisioned: the Distribution Wizard is
  pending, which the checks say and which stops none of the scenarios.

Order of work: the profile and the log file; `xinit check --health`; the thread dumps and the
report; `xinit run`, the sidecar image and the compose example; the Kubernetes example; XINIT-7;
then the docs, a review and the full runs.

## Tasks

### 4.1 The profile `container` and the log file (done)

As [../checks.md](../checks.md) describes. Found while coding:
- The process check says `unknown`, reason `no-jvm`, when no JVM is in sight: xinit cannot tell
  a stopped XWiki from a PID namespace that is not shared. The http check tells a stopped XWiki.
- In a log file the time of an error is the date of the last line XWiki logged before it. The
  JVM and xinit have to use the same time zone.
- `Exception: java.lang.OutOfMemoryError thrown from the UncaughtExceptionHandler` is another
  line the JVM writes when it runs out of memory: it counts now, in the journal too.
- With a small heap the JVM of the official image ended at once, and the errors it printed
  itself were not in `xwiki.log`: the oom check sees what XWiki logged, not more.

### 4.2 `xinit check --health` (done)

As [../containers.md](../containers.md) describes, with the example image
`container/examples/xwiki-health.Dockerfile`. Found while coding:
- **Only the checks of `ACT_ON` run**: the others cannot change the answer, and the time of a
  health check is short. So `--health` takes no check.
- **A maintenance makes the answer healthy**, as it stops `xinit watch` from restarting: an
  administrator who works on XWiki in its container is not cut short by the runtime.
- **The time is the one of `HTTP_TIMEOUT`**: the example image lowers it to 10 seconds. There is
  no other time limit in xinit.
- **Healthy is not ready**: XWiki that starts is healthy, so Docker says `healthy` from the
  first check. A readiness probe is another question, left open.
- **The container tests are a suite of their own** (`tests/container/`, `--suite container`):
  they run on the host with Docker, against the official image.

### 4.3 Thread dumps and the report (done)

As [../reporting.md](../reporting.md) and [../containers.md](../containers.md) describe. Found
while coding:
- **`jattach` hangs on a frozen JVM**: it has 15 seconds, then the signal is tried.
- **The tools are tried before the signal everywhere**, also on a host: root with `jattach`
  installed gets its dumps without the journal. The periodic job of a host is not root and not
  the user of the JVM: it goes on with the signal.
- **A log file serves a host too**: the thread dumps of a JVM whose output goes to a file, as
  `catalina.out`, are read from it.
- **Root reads a log file as the owner of its directory** when that is another user.
- **The sockets of a sidecar are its own**, not those of XWiki: the section is left out unless
  the two share their network.
- **The image of xinit came with this step**, since the tests of the thread dumps need it:
  323 MB on Debian, of which the clients of the databases are the most. Step 4 made it smaller.

### 4.4 `xinit run` and the compose example (done)

As [../containers.md](../containers.md#xinit-beside-xwiki) describes. Found while coding:
- **The image of xinit is on Alpine**: 11 MB to pull and 26 MB unpacked, in place of 323 MB on
  Debian.
  xinit needed two changes to run there: grep 3.12 warns of a backslash before a slash, and
  musl words a name that does not resolve in its own way. The clients of the databases are a
  build argument.
- **A third container holds the PID namespace**, see above: found when stopping the sidecar
  killed XWiki for good.
- **A stopped process takes `SIGTERM` when it continues only**: the restart sends `SIGCONT`
  too, as systemd does, and `SIGKILL` a minute later.
- **`docker kill`, with any signal, turns the restart policy off** until the container is
  started again: the tests freeze the JVM from inside the namespace.
- **By default xinit tells, once, and restarts nothing**: a new notification, `failing`.
- **With the profile set, xinit checks an XWiki whose JVM is gone**: else there is no
  installation in sight, and nothing to check.
- **What `xinit watch` records goes to the output of the container** under `xinit run`.

### 4.5 The Kubernetes example (done)

`container/examples/k8s.yaml`, as [../containers.md](../containers.md#kubernetes) describes.
Decided with the project lead while coding: **Kubernetes is not supported yet.** The manifest
and a few lines of documentation make xinit ready for it; no test runs it.
- It was validated against the schemas of Kubernetes 1.34 and by the API server of k3s in a
  dry run, by hand. k3s starts on the machine of the sessions, but no pod does: the kubelet of
  1.35 and later refuses cgroup v1, and 1.34 fails to create a pod sandbox there.
- **xinit reaches the official image through a volume**: an init container copies it, and the
  probe runs it there. No derived image is needed.
- **The image of xinit is 11 MB to pull, 26 MB unpacked**: the 37 MB of step 4 was the sum of
  the two, which Docker shows with the containerd image store.

### 4.6 Log rotation (XINIT-7) (done)

On a host, `xinit setup` gives the log file that `LOG_SOURCE` names to logrotate, as
[../acting.md](../acting.md#the-log-file-of-xwiki) describes. Scenario S-SETUP-04.
- **The issue asked for a rotation by size, at each restart of Tomcat.** logrotate does it every
  day without a restart, which `copytruncate` allows, and keeps `LOG_ROTATE_KEEP` files.
- **Only for a log file the administrator names**: nothing finds a `catalina.out` by itself.
  With the packages the log source is the journal, and nothing is written.
- **logrotate refuses a file that two entries name**, each day, and the Debian package of
  Tomcat has an entry for its own `catalina.out`: setup asks logrotate what it rotates before
  it adds an entry, and takes its own back when another appears.
- **In the directory of another user logrotate works as that user** (`su`): without it, run by
  root, it would create its files there as root.
- **Nothing in containers**: setup is for a host with systemd.

### 4.7 Review (done)

Two independent reviews of the whole phase, then these changes:
- **A failure that was told is not a restart that did not help**: once `CONTAINER_RESTART` is
  set, the next run restarts an XWiki that xinit had only told to fail.
- **A heap error in the log file is told** also when the journal of the host cannot be read.
- **`xinit setup` gives the periodic job the group that reads the log file**, or warns.
- **A run of `xinit watch` under `xinit run` has 15 minutes**, and a signal that comes just
  before the pause ends the loop at once.
- **The JVM that xinit stops is still the one it checked**: a JVM that ended during the report
  gets no signal, and the restart is told as not done by xinit.
- **In a pod, the JVM of another container is not taken for the one of XWiki**, and a JVM
  that nothing tells to be the one of this container gets no signal.
- **Who decides what is at the path of a log** is looked for on a host in each directory above
  it, and through its links: root reads, and logrotate works, as that user. The first version
  of this stopped at the directory itself; the second was too strict for volumes, where only
  the directory counts. The reading of a log file has a size and a time limit, and is never
  done with the group of root. Tried as root with real users and links, since the fake `stat`
  of the unit tests cannot show it.
- **The docs say that a sidecar in the PID namespace of XWiki and XWiki trust each other**,
  that xinit needs the time zone of XWiki, and that a sidecar which shares nothing sets
  `ACT_ON=http`.

Known, and left as they are:
- `xinit run` is not tested with a signal during a run: the compose test stops it during a
  pause.
- In a log file, an error that the JVM prints before XWiki logs its first dated line has no
  date, and is not counted.

## Acceptance
- `docker compose up` with the example gives an XWiki that xinit watches, and finds healthy.
- `docker kill -s STOP` on the JVM gives `unhealthy` within the configured retries. A JVM that
  is stopped gives no thread dump: the report of the sidecar holds one taken through the shared
  PID namespace on a JVM that runs.
- On a host, a log file that `LOG_SOURCE` names is rotated by logrotate, as the owner of its
  directory, and logrotate reports no error with the entry of xinit.
- None of the container modes tries `systemctl`, or needs an added capability. A thread dump
  with `jattach` makes the JVM open a socket in its own `/tmp`.
