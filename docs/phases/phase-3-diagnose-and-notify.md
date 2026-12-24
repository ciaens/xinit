# Phase 3 — Diagnostics and notifications

Goal: when something goes wrong, the admin receives everything needed to understand it, sent the
moment it happens, through the channel they use.

## Carried over from Phase 2

What Phase 2 built, that this phase has to use ([../acting.md](../acting.md)):
- `xinit_notify <event> <message>` (`lib/xinit/notify.sh`) is the one place a notification leaves
  from. It writes a line in the system log. The events: `restart` and `flapping`, from
  `xinit watch`, and `crash`, from `xinit notify crash`, which the unit of XWiki starts when it
  stops unexpectedly. Mail and webhooks go there.
- `xinit watch` stores one thread dump before a restart, in the state directory, and keeps the
  last five. The report takes over from there (three dumps, the summaries).
- A job that is not root asks root for a thread dump with a request file. `jcmd`, when there is
  a JDK, has to run as the user of the JVM: that needs a third request, or `xinit report` run by
  root.
- The state of the job holds the result of each check of the last run (`RESULTS`), the count of
  failed runs and the times of the restarts: what a status command or a metrics file needs.
- A maintenance stores who set it and why. `MAINTENANCE_REMINDER` is still to do.
- The crash notification says what systemd said ("Failed with result 'signal'"). The report of a
  crash cannot take a thread dump: the JVM is gone.
- The oom check counts the lines the JVM writes itself. A JVM started with
  `-XX:+ExitOnOutOfMemoryError` turns a heap error into a crash, which systemd repairs and
  notifies at once: worth proposing through `JVM_OPTS_APPEND`.

## Decisions

Taken before the work started:
- **Mail goes by SMTP, with `curl`**, to `MAIL_SMTP_URL` (default `smtp://localhost:25`), not
  through `sendmail`. The periodic job runs with `NoNewPrivileges`, and the `sendmail` of postfix
  and of exim needs setgid or setuid. `curl` is already required. A host without a listening
  mail server names a relay.
- **No `jcmd` in this phase**: thread dumps come from `kill -3` and the journal. The packages
  bring a JRE, and `jcmd` has to run as the user of the JVM, which would take a third request to
  root.
- **The webhook URL is in a credentials file**: `xinit.conf` is readable by everyone, and such
  a URL is a secret. It never goes on a command line. (Changed with the webhook: xinit reads the
  file and checks it, where `curl` was to read it itself.)
- **`xinit db sanity` moves to Phase 6**: the SQL integrity script of 1.3 has nothing to do with
  diagnostics.
- **XINIT-7: no logrotate snippet now.** The Debian packages log to the journal.
- **The tests use stub SMTP and webhook listeners** in perl, inside the test container, as the
  two-instance scenario does. No image is rebuilt.

Order of work: `xinit report`; notifications by mail; webhook; Prometheus; then the changes to
`xinit setup`, the docs, a review and the full runs.

## Tasks

### 3.1 `xinit report [--output FILE]` (done, without the sending)

Built as [../reporting.md](../reporting.md) describes. What differs from the first plan:
- **The threads that use the CPU come from the dumps**, not from `top -H`: HotSpot prints the CPU
  time of each thread (`cpu=…ms`), and the difference between two dumps says the same, without
  another tool nor the mapping of thread ids.
- **XWiki's configuration files are not copied**, so there is nothing to redact in them: a
  redaction by key name would miss secrets, and the archive leaves by mail. What is redacted: the
  command line of the JVM, by option name, and the secrets xinit can read itself, wherever they
  show.
- **Run by root on a state that belongs to the user of the job, root builds the archive and that
  user only stores it.** Running the whole command again as that user, as `xinit maint` does,
  would lose the groups the job gets from its unit: it could not read the journal.
- `xinit watch` builds the whole report before a restart, where it stored one thread dump: its
  JSON has `report` in place of `thread_dump`.
- The out-of-memory part is the `oom` check, whose result is in the report (`oom` in the JSON,
  for the `[OOM]` prefix of a subject).
- The DNS trace (XINIT-5) is `dns.txt`, and it is in the summary too.

### 3.2 Notifications (`lib/xinit/notify.sh`) (done)

The journal entry, the mail and the webhook are done, as
[../notifications.md](../notifications.md) describes. Decided with the project lead before the
code:
- **The mail of a restart leaves after the restart.** The report is built first and the journal
  entry is written first. The mail then says how the restart went, and a slow mail server does
  not lengthen the outage.
- **TLS**: `smtps://` and STARTTLS are both supported. `MAIL_SMTP_TLS` is `auto` (STARTTLS
  required when xinit logs in), `yes` or `no`.
- **A host name that stops resolving is notified (XINIT-5)**, as the event `cannot-check`: the
  checks that count could not tell for `RESTART_AFTER` runs in a row. Once per episode, with a
  report. It covers the other cases in which xinit no longer sees XWiki.
- **The crash unit writes in the state directory**, to hold back the mails of a crash loop.
- **The crash unit builds a report**: the checks, the log, the system and the database, without
  thread dumps, since the JVM that crashed is gone. One per `NOTIFY_REPEAT`, also when nothing
  is sent. An `hs_err_pid*.log` file is not copied: the log names it. The unit has five
  minutes, or more when the timeouts of the checks are long: a oneshot unit has no time limit
  of its own, and one that is too short would cut the notification, which comes last.
- **The maintenance reminder waits for `MAINT_REMINDER_AFTER`** (two hours), then comes every
  `MAINT_REMINDER`.

- **The webhook (XINIT-27)** is on when its credentials file exists, with `WEBHOOK_FORMAT`
  `generic`, `slack` or `matrix`:
  - xinit reads the file itself and checks each line, so that a wrong one is told, and that
    nothing unchecked reaches `curl`;
  - a chat gets a short text, and the summary of the thread dumps stays in the mail and in
    `generic`;
  - `NOTIFY_REPEAT` counts for the mail and the webhook together, and a notification that one
    of them took is sent;
  - one webhook per instance;
  - `xinit report --send` tells the webhook too.

Found while coding:
- A text for Slack has `&`, `<` and `>` replaced, as Slack asks, and is in a block shown as it
  is: a line of the log of XWiki would else be read as a link or a mention.
- `curl` follows no redirection unless told to, and exits 0 on an HTTP error: xinit reads the
  status it prints.
- Cutting a text at a number of bytes can cut a character in two, which is no longer JSON a
  receiver takes: `iconv -c` removes what is left of it.
- `curl` sends the message as it is: xinit writes the CR LF line ends itself. Without them a
  line that starts with a dot is not escaped either.
- `curl` gives the mail server the name of the uploaded file as its own name (`EHLO`), unless
  the URL has a path: xinit puts the host name there.
- `curl` reads the login of an SMTP server from a netrc file, as for HTTP.
- `flapping` and `cannot-check` come with a report too: the same code path as a restart.
- `xinit report --send` is the report by mail (XINIT-4): to the `MAIL` list, or to
  `-o MAIL=…` for one run.

- `xinit setup` warns when the user of the job cannot read the netrc file of the mail server, or
  the credentials file of the webhook: the job then sends without a login, or to no webhook. It
  gives the command, and changes nothing of a file it did not write.

### 3.3 Prometheus textfile (done)
`xinit check --format prom`, plus `PROM_TEXTFILE_DIR`: after each `watch`, it writes
`xinit-<instance>.prom` atomically (temp file + `mv`), as [../metrics.md](../metrics.md)
describes. Decided with the project lead before the code:
- the file is named after the instance, so that two instances do not write the same one;
- a status is a number, 0 to 3, as the exit codes;
- a metric of a check is `xinit_<check>_<metric>`;
- the file also has what `xinit watch` knows: its last run, the failed runs in a row, the
  restarts, the maintenance;
- the user who runs `xinit watch` writes the file, readable by all. Root does not write in a
  directory another user owns.

Found while coding:
- The label is `xinit_instance`, not `instance`: Prometheus gives that name to the target it
  reads from, and renames a label of the same name in what it reads to `exported_instance`.
- The Debian package of node_exporter reads `/var/lib/prometheus/node-exporter`, which belongs
  to root (0755): the user of the job cannot write there until `xinit setup` gives it a way.
- The file is written before the run acts: it says what led to a restart.

- With `xinit setup`, the job writes in a directory of its own, `/var/cache/xinit`, and setup
  links the file in `PROM_TEXTFILE_DIR`. Not a group or an ACL on the directory of the
  collector: root would then write, or the job would, in a directory that belongs to neither.
  node_exporter follows the link, and reports one that leads to nothing as an error: setup
  starts one run of the job before it makes the link.

### 3.4 Logs (XINIT-7) (done in Phase 4)
- Debian packages log to the journal or `/var/log/xwiki`, so nothing to rotate.
- For WAR installs writing `catalina.out`, `xinit setup` could install a logrotate snippet with
  `copytruncate`. Left out of this phase, as decided above: it came with
  [Phase 4](phase-4-containers.md).

## Acceptance
- A hung-XWiki scenario gives a mail captured by a mail server stub in the test container, with
  three thread dumps, the URL summary, the DB activity and no secrets. `grep` checks against the
  known test passwords prove the redaction. (S-NOTIFY-01)
- A kernel or heap OOM scenario gives a subject with `[OOM]`, and an old OOM from before the last
  start does **not**. (S-NOTIFY-02)
- A webhook scenario sends a POST to a listener in the test container, with the expected JSON.
  (S-NOTIFY-03)
