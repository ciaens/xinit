# CLAUDE.md

Guidance for agents working in this repository.

## What this is

Xinit monitors XWiki instances: checks, restarts, diagnostics, notifications, and service
hardening.
- `xinit-application/` is the legacy 1.3.x tool. Leave it untouched; old instances keep running it
  until they are upgraded.
- Xinit 2 is a redesign in Bash, in `bin/`, `lib/xinit/` and `tests/`. Start with
  `docs/README.md`:
  - `DESIGN.md` is the architecture and the decisions already made;
  - `ROADMAP.md` lists the phases and their Jira issues;
  - `phases/phase-N-*.md` holds each phase's tasks and acceptance criteria;
  - `TESTING.md` is the test procedure and the scenario catalogue;
  - `test-env.md` describes the test images;
  - `checks.md` is the reference of `xinit layout` and `xinit check`;
  - `containers.md` is the reference of xinit with XWiki in containers;
  - `acting.md` is the reference of `xinit setup`, `xinit watch` and `xinit maint`, and of the
    state and lock of an instance;
  - `reporting.md` is the reference of `xinit report`;
  - `notifications.md` is the reference of the notifications: the journal entries, the mail and
    the webhook;
  - `metrics.md` is the reference of the metrics for Prometheus.

What exists: `xinit layout` and `xinit check` (Phase 1), which only read, `xinit maint`,
`xinit watch` and `xinit setup` (Phase 2), with the commands the installed units run (`act`,
`notify`, `warmup`), `xinit report` with the notifications by mail and to a webhook, and the
metrics for Prometheus (Phase 3). Phase 4 (containers) added the profile `container`,
`LOG_SOURCE=file:` and `xinit check --health`, with the example image
`container/examples/xwiki-health.Dockerfile`; `xinit report` works in a container;
`container/Dockerfile` is the image of xinit for a sidecar, on Alpine; `xinit run` runs
`xinit watch` there, which restarts XWiki on request (`CONTAINER_RESTART=signal`), with the
example `container/examples/compose.yaml`. `container/examples/k8s.yaml` is an example for
Kubernetes that no test runs: Kubernetes is not supported yet. On a host, `xinit setup` gives a
log file that `LOG_SOURCE` names to logrotate.

Load the XWiki plugin from https://github.com/xwiki/xwiki-dev-llm (clone it, then
`claude plugin marketplace add <clone>` and `claude plugin install xwiki@xwiki-dev-llm`). It holds
the XWiki conventions, and its `xwiki-jira` skill is used for Jira.

## Commands

```bash
tests/run.sh --suite lint --suite unit          # fast, no Docker
```

```bash
tests/run.sh --suite integration --variant tomcat10-pgsql   # needs Docker and the test image
```

```bash
tests/run.sh --suite container                  # needs Docker and the official image of XWiki
```

```bash
tests/fixtures/collect.sh                       # rebuild tests/fixtures/ from the test images
```

- Results go to `tests/results/<timestamp>/summary.json`.
- `make help` lists the Makefile targets.
- Test images: `tests/env/xwiki-env.sh build|start|wait|exec|rm|pull|push <variant>`, with the
  variants in `tests/env/variants`.

## Conventions

- **Commit messages**: `XINIT-NN: …` for an issue, `[Misc] …` otherwise. End each one with exactly
  these two trailers, and no other trailer:
  ```
  Co-Authored-By: Clément Christiaens <commits@ciaens.me>
  Co-Authored-By: Claude <noreply@anthropic.com>
  ```
- **Jira (jira.xwiki.org)**:
  - New issues are short and named after the problem they address, never "phase N" or "rewrite"
    issues. The project lead sets reporter and assignee afterwards.
  - Comments state only the core idea ("Planned: …"), with no reference to phases, the rewrite,
    or design documents on a fork.
- **Security**: XWiki's security policy applies. A vulnerability, in xinit or in XWiki packaging,
  goes into a Jira issue with the `Confidential` security level. It is never described in this
  public repository: code, docs, comments or commit messages.
- **Shell**: `shellcheck -x -S warning` must be clean. Annotate any exception in the code.
  - `xinit layout` and `xinit check` write nothing, not even a temporary file. So `bin/` and `lib/`
    use no here-string (`<<<`) and no here-document on a variable: bash may back them with a
    temporary file. Use a pipe or `< <(printf …)`.
  - A value from a configuration or XML file never reaches a command unchecked: put `--` before
    it, or validate it first. A password never goes on a command line.
  - A configuration key `KEY` is set in the environment as `XINIT_KEY`, so no shell variable of
    xinit may have that name.
  - A function called as `$(…)` runs in a subshell: a variable it sets is lost.
  - A log file is read with `xinit_logfile_tail`: as root, in the directory of another user,
    it reads as that user, never with the group of root, and not for ever.
  - Who decides what is at a path is `xinit_path_keeper`'s to tell: on a host each directory
    above counts, and a link only when root alone can change it; in a container the directory
    itself. Root opens a log, and lets logrotate work, as that user, and not at all when more
    than one decides. The fake `stat` of the unit tests cannot prove it: try it as root with
    real users and links.
  - Root never writes in a directory that belongs to another user: a command that has to write
    there runs again as that user (`xinit_state_become_owner`). A state file is written with
    `xinit_state_write` and read with `xinit_state_read`, never sourced.
  - Nothing is opened or written, as root, in a directory another user owns. What root reads
    from such a directory (a state file) is data: never a path, never a command, and its control
    characters are removed before it is shown.
  - A command that runs as another user gets no terminal and none of root's environment
    (`xinit_state_become_owner`).
  - A function that `xinit watch` calls returns an error, with its reason in a variable: it
    never ends xinit itself (`xinit_report_build`).
  - A temporary file or directory is created with `mktemp`, for its owner only, and removed when
    the command ends, also when it fails.
  - A function that removes temporary files at the end is registered with `xinit_on_exit`:
    there is one `EXIT` trap, in `lib/xinit/core.sh`.
  - What `curl` needs to send a mail or to call a webhook goes on its standard input
    (`--config -`), after it was checked: an address, a URL or a path never goes on its command
    line.
  - The URL and the headers of a webhook are secrets: they are in no log and in no error.
  - Root makes or removes a link only in a directory that root alone can write in
    (`_xinit_setup_root_dir`), and removes only a link that is the one setup makes.
  - The time comes from `xinit_now`, so that tests can set it with `XINIT_TEST_NOW`.
  - What xinit records in the system log goes through `xinit_log_journal` or
    `xinit_notify_journal`: under `xinit run` it is the output of the container.
  - `kill` is a bash builtin, which a unit test cannot replace: send signals with `xinit_signal`.
    A unit test must never signal a real process: the PIDs of the fixtures are not ours.
- **Configuration keys**: `etc/xinit.conf.example` is their reference. A unit test fails when it
  does not list every key with its real default.
- **Unit test fakes**: a fake that xinit runs through `env -i` gets no variable of the test: write
  paths out in its body (`"... >'$FAKEBIN/x'"`), never `"$FAKEBIN"` to be expanded when it runs.
- **Unit tests that source the libraries**: xinit sets an `EXIT` trap in place of the one bats
  tells a failure with, and a test that fails then has no result at all. Put the trap of bats
  back once xinit was called (`libraries` in `tests/unit/notify.bats`).
- **Tests**: assert on xinit's machine output (`--format json`, exit codes), never on human-readable
  text. For a check result, assert its `status` and its `reason`. Each xinit scenario test starts with its scenario id from `docs/TESTING.md`. A scenario
  whose phase is not implemented calls `skip "Phase N"`.
- **Work with the project lead step by step**: short answers, one step at a time, ask before
  outward-facing actions (publishing, triggering CI, writing to Jira outside what was agreed).

## Facts that are easy to get wrong

These are verified on XWiki 18.9.0 / 17.10 with the Debian packages. The details are in the docs.
- JVM options for Tomcat go in `JDK_JAVA_OPTIONS`. A `JAVA_OPTS` set in the unit is overridden by
  the start script, which sources `/etc/default/tomcatN`.
- The packages pull in a JRE, which has no `jcmd`. Thread dumps then mean `kill -3` and the journal.
- With the database down, cached pages are still served.
- XWiki 18 needs Java 21, so Debian 12 runs the LTS. `xwiki-*-mysql` needs Oracle's
  `mysql-server`, which Debian lacks. Tomcat 9 is not supported.
- A restarted XWiki first refuses connections, then accepts them without answering, then answers
  `202` ("XWiki is initializing"), then `200`.
- A fresh XWiki answers `302` to `…/bin/distribution/XWiki/Distribution` on page requests, but
  not on REST requests. The provisioned test images never show it.
- The journal read with `-o cat` has no empty line: in a thread dump, nothing separates two
  threads but the `"name"` line of the next. XWiki names a request thread `<name> - <URL>`, and
  HotSpot prints `cpu=…ms` and `nid=` for each thread.
- `awk` is mawk on Debian 13 and Ubuntu, gawk on Debian 12: `lib/xinit/threads.awk` and the awk
  programs in `lib/` use what both have (no `{n}` in a regular expression, no `asort`).
- A JVM stopped with `kill -STOP` gives no thread dump: `kill -3` stays pending. `systemctl
  restart` still works on it, since systemd sends `SIGCONT` after `SIGTERM`.
- `OnFailure=` does not fire for a crash that `Restart=` repairs: the unit only enters the failed
  state when systemd gives up. `ExecStopPost=` runs at each stop, with `$SERVICE_RESULT`.
- `LoadCredential=` does not work in the Docker test containers: the credentials directory is
  not visible to the service.
- `systemctl show` works for an unprivileged user; `systemctl restart` answers "Access denied"
  (the test images have no polkit).
- On cgroup v2, systemd knows when the kernel's OOM killer killed a process of a unit: it ends
  the unit with `Result=oom-kill` and leaves it `failed`. Only `Restart=on-failure` or `always`
  starts it again: the units of the packages do not (seen with systemd 252, 257 and 259). On
  cgroup v1 it sees a process killed by a signal, and they do.
- systemd 259 words that kill differently in the journal ("The kernel OOM killer killed some
  processes in this unit"). The `Result` of the unit does not depend on the wording.
- `journalctl` exits 0 for a user who may not read the journal, and prints a notice instead.
- `systemctl show -p ControlGroup` gives the path the kernel uses in its OOM messages, container
  prefix included.
- bash 5.2 reads `&` in the replacement of `${var//pattern/replacement}` as the matched text,
  unless the replacement is quoted.
- `curl` sends a mail as the file is: it adds no CR, and only escapes a leading dot after a
  CR LF. Without a path in the `smtp://` URL, it gives the server the name of the uploaded file
  as its host name. It reads an SMTP login from `--netrc-file`.
- `curl` follows no redirection unless told to, and exits 0 on an HTTP error unless told to
  fail: xinit reads the status from `write-out`. It expands `[…]` and `{…}` in a URL unless
  `globoff` is set.
- Prometheus gives the label `instance` to the target it reads from: a label of that name in a
  textfile becomes `exported_instance`. xinit's label is `xinit_instance`.
- The Debian package `prometheus-node-exporter` reads `/var/lib/prometheus/node-exporter`, which
  belongs to root (0755). The collector takes the files that end with `.prom` only.
- The textfile collector follows a link to a `.prom` file, and reports one that leads to
  nothing as an error (`node_textfile_scrape_error 1`). With `xinit setup`, the job writes in
  `/var/cache/xinit` (`CacheDirectory=`, its own under `ProtectSystem=strict`), and setup links.
- `awk -v name=value` reads a backslash in the value as the start of an escape: pass such a
  value in the environment (`ENVIRON`).
- shellcheck takes a variable once set to a number for a number everywhere in the file: a
  `local maintenance=0` makes `X[REASON]=maintenance-unknown` a warning (SC2100).
- `iconv -c` exits 1 when it removed something, and still prints the rest.
- Slack asks to replace `&`, `<` and `>` in the text of a message; Mattermost takes the payload
  of a Slack incoming webhook.
- `logger --journald` reads `FIELD=value` lines from its standard input, and succeeds without a
  word when there is no journal.
- bash keeps a `HOSTNAME` it finds in its environment: a unit test sets the host name that way.
- The official image of XWiki (`xwiki:lts-postgres-tomcat`) has no `HEALTHCHECK`, runs the JVM
  as root and as its first process, and has a JRE: no `jcmd`. It has no client of the database.
  Its `xwiki.log`, in the permanent directory, holds what XWiki logs: what the JVM prints itself
  is in the output of the container only, a `kill -3` thread dump included.
- From a container that shares the PID namespace of XWiki, `/proc/<pid>/root` and `jattach` work
  for the user of the JVM with the default capabilities, and not for another user.
- A container that joins the PID namespace of another is killed (137) when that other one
  stops, and Docker does not start it again, whatever its restart policy: the compose example
  has a third container that only holds the namespace. The first process of a namespace gets
  no `SIGKILL` nor `SIGSTOP` from inside it.
- `docker kill`, with any signal, marks a container as stopped by hand: its restart policy no
  longer applies until it is started again. A test that expects a restart by Docker freezes
  the JVM from inside the namespace (`docker exec … kill -STOP`).
- A process stopped with `SIGSTOP` takes `SIGTERM` when it continues only; `SIGKILL` ends it
  at once.
- The image of xinit is Alpine: musl, busybox, and the GNU tools that are installed on top.
  grep 3.12 warns of a backslash before a slash in an expression; musl says "Name does not
  resolve". The unit suite passes there (`apk add bats python3`, then `bats tests/unit`).
- bash runs a signal trap once the command in the foreground has ended, and, killed by
  `SIGTERM` while it waits for one, does not run its `EXIT` trap: `xinit run` lets a run end.
- Docker and compose restart nothing when a container is unhealthy.
- `docker images` shows the compressed and the unpacked size of an image added up when Docker
  stores its images with containerd: the layers of a manifest tell what a pull costs.
- k3s 1.34 starts in a container of this session (`rancher/k3s`, `--privileged`), and its API
  server answers a dry run, but no pod starts there. Kubernetes 1.35 and later refuse
  cgroup v1.
- `jattach <pid> threaddump` prints two lines of its own before the dump, and waits for ever on
  a JVM stopped with `kill -STOP`. `jcmd <pid> Thread.print` prints `<pid>:` first.
- A unit test never asks a real JVM: `jattach` and `jcmd` are fakes that fail, unless a test
  replaces them. A machine with a JDK has a real `jcmd` on its `PATH`.
- `/proc/<pid>/ns/net` tells whether two processes share their network: a container beside
  XWiki sees its own sockets with `ss`, not those of XWiki.
- A process inside a container of this session cannot reach the proxy (it listens on the
  loopback of the host): an image build that installs packages needs `--network host`, and a
  base image that trusts `/root/.ccr/ca-bundle.crt` (`xc_build_sidecar`). The proxy refuses
  plain HTTP. Alpine's packages come over HTTPS.
- The entry point of the official image is a script that ends in the JVM: for its first
  seconds the first process of the container is not `java` yet. The official image, not
  provisioned, answers the wizard (302) less than a minute after its start.
- Docker keeps the exit code and the output of the last five health checks
  (`docker inspect -f '{{json .State.Health}}'`). A success during the start period makes the
  container `healthy` at once.
- The container tests (`tests/container/`) start their own containers in `setup_file` and
  remove them in `teardown_file` (`xc_cleanup`). `.dockerignore` keeps everything but `bin`,
  `lib` and `etc` out of an image build.
- The unit test fixtures of the test images stand for hosts that run systemd
  (`run/systemd/system` exists there): `docker-postgres-tomcat` is the official image.
- logrotate refuses a log file that two entries name, also through a wildcard: it skips the
  second file and exits 1, each day. `logrotate -d` reads the configuration and changes nothing;
  it prints `considering log <path>` for each file it would handle. Run by root without `su`, it
  creates its files as root in the directory of the log. The Debian package of Tomcat has an
  entry for `/var/log/tomcat10/catalina.out`. The test images with PostgreSQL have logrotate
  (`postgresql-common` brings it), those with MariaDB do not.
- Guests can read most pages, REST included. To check credentials, use
  `/bin/admin/XWiki/XWikiPreferences`: 200 for an admin, 403 for a logged-in user, 302 for a guest.

## Environment notes (cloud sessions)

- Docker may need starting: `dockerd > /tmp/dockerd.log 2>&1 &`. After a machine restart it can
  refuse to start because of a stale `/var/run/docker.pid`: remove that file first.
- `docker exec` runs with umask 0000: what a test creates in a container is world-writable unless
  it sets a mode.
- A test container mounts the repository. Do not edit `bin/`, `lib/` or `tests/integration/`
  while an integration run is in progress.
- Behind the session's HTTPS proxy, export `XINIT_TEST_CA=/root/.ccr/ca-bundle.crt` before
  building or starting test images.
- Docker Hub can rate-limit (429). Retry later, or take a base image from a mirror with
  `BASE_IMAGE=mirror.gcr.io/library/<image>`; GitHub's runners are not affected.
- This machine has cgroup v1. systemd 258 and later need cgroup v2: the Ubuntu 26.04 variant
  (systemd 259) does not boot here, and is built and tested by the workflows only.
- The result archives of a workflow run cannot be downloaded from here (the proxy refuses
  GitHub's storage host). `tests/run.sh` prints what each failed test said: read the job log.
- This session's GitHub access cannot start a workflow (`workflow_dispatch` answers 403): ask
  the project lead to run `gh workflow run integration.yml --repo <fork> --ref master`.
- Bash reads a running script as it executes it. Never edit `tests/env/*.sh` while a build runs from
  them: run long builds from a copy.
