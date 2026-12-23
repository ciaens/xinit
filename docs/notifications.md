# Notifications

What xinit tells the administrator, and how. The code is `lib/xinit/notify.sh`.

A notification is always an entry in the system log. With `MAIL` set, it is also a mail. With a
credentials file for a webhook, it is also a request to that URL.

| Event | Sent by | When | With a report |
|---|---|---|---|
| `restart` | `xinit watch` | XWiki was restarted, or the restart failed | yes |
| `flapping` | `xinit watch` | `MAX_RESTARTS` restarts did not help: no more restart until a healthy run | yes |
| `failing` | `xinit watch` | in a container, XWiki has failed for `RESTART_AFTER` runs in a row, and xinit restarts nothing there unless told to: once, until a healthy run | yes |
| `cannot-check` | `xinit watch` | the checks of `ACT_ON` could not tell for `RESTART_AFTER` runs in a row | yes |
| `crash` | `xinit notify crash`, from the unit of XWiki | XWiki stopped without being asked to | yes, without thread dumps |
| `maintenance` | `xinit watch` | a maintenance lasts | no |
| `report` | `xinit report --send` | someone asks for a report to be sent | yes |

- `cannot-check` is how a host name that no longer resolves is told (reason `dns` of the `http`
  check): xinit does not restart XWiki for it, and no longer knows how XWiki is. It is notified
  once, until a run finds XWiki healthy, and not during a maintenance. The mail holds what the
  resolver of the host answers.
- `crash`: the entry in the system log is written at once. The checks then run and a report
  is built, which takes some seconds: the mail and the request to the webhook come after. The
  report has no thread dump, since the JVM that crashed is gone. There is one report per
  `NOTIFY_REPEAT`, also when no mail and no webhook is set: an XWiki that crashes again and
  again does not fill the disk. A report that cannot be built stops nothing: the system log
  says why, and the crash is notified without it. The report and the mail count
  `NOTIFY_REPEAT` from the same time, so that the mail that is sent is the one with the report.
- `maintenance`: the first reminder comes when the maintenance has lasted `MAINT_REMINDER_AFTER`
  (two hours), the next ones every `MAINT_REMINDER` (one hour). `MAINT_REMINDER=0` turns them
  off. A maintenance of the default two hours ends before the first reminder: only a longer one,
  set with `--for`, is reminded.

## The system log

```bash
journalctl -t xinit XINIT_EVENT=restart
```

```bash
journalctl -t xinit XINIT_INSTANCE=default -o json
```

Each notification is one entry, written with `logger --journald`:

| Field | Value |
|---|---|
| `MESSAGE` | `instance <name>: notification (<event>): <what happened>` |
| `XINIT_INSTANCE` | the instance |
| `XINIT_EVENT` | the event |
| `XINIT_CHECK` | the checks it is about, separated by spaces; absent when there is none |
| `XINIT_STATUS` | the status of the checks of that run; absent when no check ran |
| `PRIORITY` | 4 (warning), or 5 (notice) for `maintenance` and `report` |

The entry is written before a restart, and whatever becomes of the mail and of the webhook.

## Mail

| Key | Default | Meaning |
|---|---|---|
| `MAIL` | | who gets the mails: addresses separated by spaces or commas. Empty: no mail |
| `MAIL_FROM` | `xinit@<host name>` | the sender |
| `MAIL_SMTP_URL` | `smtp://localhost:25` | the mail server: `smtp://host[:port]`, or `smtps://host[:port]` for TLS from the first byte |
| `MAIL_SMTP_TLS` | `auto` | STARTTLS on an `smtp://` server: `yes` (required), `no` (never), `auto` (required when xinit logs in) |
| `MAIL_SMTP_NETRC` | `/etc/xinit/credentials/smtp.netrc`, when it exists | the login and password of the mail server |
| `MAIL_ATTACH_MAX` | `5000` | a report larger than this, in kilobytes, is not attached. `0`: never attach |
| `NOTIFY_REPEAT` | `1h` | the same notification is not sent again within this time, by mail or to the webhook |

- **The mail goes by SMTP, sent by `curl`**, not through `sendmail`: the periodic job may gain no
  privilege, and the `sendmail` of postfix and of exim needs one. A host without a mail server
  names its relay in `MAIL_SMTP_URL`.
- **Nothing of it is on a command line**: `curl` reads the server, the addresses and the path of
  the message from its standard input, and the password from the netrc file. `MAIL`, `MAIL_FROM`
  and `MAIL_SMTP_URL` are checked first: a value that is not an address, or not such a URL, stops
  the command before it does anything.
- **The password is not sent in clear** unless `MAIL_SMTP_TLS=no` says so: with a netrc file,
  `auto` requires STARTTLS, and a server that has none gets no mail. The netrc file holds one
  line, `machine <host of MAIL_SMTP_URL> login <user> password <password>`, and is readable by the
  user who runs xinit only.
- **The subject** is `[xinit] <instance> on <host>: <what happened> (<checks>)`, for example
  `[xinit] default on wiki1: XWiki restarted (http)`. It starts with `[xinit] [OOM]` when the
  `oom` check of that run found an out-of-memory error, or when systemd says the kernel killed
  XWiki for memory (`oom-kill`). A heap error older than the last start of the JVM does not
  count: the `oom` check does not see it. A kill by the kernel counts for `OOM_WINDOW`.
- **The text** is what happened, the instance, the host and the time, then the summary of the
  report: the results of the checks, the JVM, the database, the sockets and what the thread dumps
  say ([reporting.md](reporting.md)). No line is longer than 900 characters, and control
  characters are replaced by spaces: part of it comes from the log of XWiki, where a remote user
  can have a line written.
- **The report is attached** when it is not larger than `MAIL_ATTACH_MAX`. Otherwise the mail
  says where it is stored.
- **The mail of a restart leaves after the restart**, and says how it went. A mail server that
  does not answer is given up after 30 seconds, and stops nothing: the entry in the system log
  says `mail not sent`, with the error of `curl`.
- **Within `NOTIFY_REPEAT`**, a notification of the same event about the same checks is not
  sent again, by mail or to the webhook: the two count together. The next one says how many were
  held back. One that neither the mail server nor the webhook took does not count; one that a
  single of them took does, and the other is not tried again before `NOTIFY_REPEAT` has passed.
  `xinit report --send` is always sent. What was sent is remembered in
  `<STATE_DIR>/<instance>/notify`.
- The message is built in a temporary directory that only its owner can read, and removed once
  `curl` has ended.

The headers `X-Xinit-Instance` and `X-Xinit-Event` let a mail filter sort the mails.

## Webhook

| Key | Default | Meaning |
|---|---|---|
| `WEBHOOK_CREDENTIALS` | `/etc/xinit/credentials/webhook`, when it exists | the file with the URL of the webhook |
| `WEBHOOK_FORMAT` | `generic` | what is sent: `generic`, `slack` (also for Mattermost) or `matrix` |

The webhook is on when its file exists. No key holds the URL: whoever has it can post, so it
is a secret, and `xinit.conf` is readable by everyone.

```
# /etc/xinit/credentials/webhook
https://hooks.example.org/services/T000/B000/XXXXXXXX
```

- **The file** has the URL on its first line (`https://`, or `http://`), then up to 10 HTTP
  headers to send with it, one per line (`Authorization: Bearer <token>`). Empty lines and lines
  that start with `#` are skipped. It is readable by the user who runs xinit only.
- **xinit reads the file and checks each line** before `curl` is given it: a first line that is
  not a URL, or a next one that is not a header, stops the command before it does anything, and
  the error does not show the line. `curl` then reads the URL, the headers and the path of what
  to send from its standard input: nothing of it is on a command line.
- **The URL is in no log** and in no error message, nor are the headers.
- **The certificate of an `https://` server is checked**, and nothing turns that off. A
  redirection is not followed. An answer that is not a success (2xx) is a failure.
- **The request leaves after the restart**, as the mail does. A server that does not answer is
  given up after 30 seconds, and stops nothing: the entry in the system log says
  `webhook not sent`, with the error of `curl` or the status the server answered.
- **The report is not sent**: it stays on the host, and the request says where.
- **One webhook per instance**: the configuration of an instance can name another file.

### `generic`

A `POST` of one JSON object, for a receiver of your own:

| Member | Value |
|---|---|
| `instance`, `host` | the instance, and the name of the host |
| `event` | the event |
| `title` | what happened, in a few words: `XWiki restarted` |
| `subject` | the subject of the mail: `[xinit] default on wiki1: XWiki restarted (http)` |
| `message` | what happened, and for a restart how it went. Cut at 3000 bytes |
| `checks` | the checks it is about, as an array |
| `status` | the status of the checks of that run; `null` when no check ran |
| `oom` | `true` when the subject of the mail has `[OOM]` |
| `time` | when, in UTC: `2027-01-15T08:00:00Z` |
| `held` | how many notifications like this one were held back since the last one sent |
| `report` | the path of the report on the host, or `null` |
| `summary` | the text of the mail after its first lines: the summary of the report. Cut at 50000 bytes |

### `slack`

A `POST` of `{"text": "…"}`, which Slack and Mattermost take as an incoming webhook. The text is
short: the subject of the mail, then what happened, the results of the checks and the path of
the report. The summary of the thread dumps is for the mail.

- The text is cut at 3000 bytes.
- What follows the first line is in a block that the chat shows as it is, and `&`, `<` and `>`
  are replaced as Slack asks: part of the text comes from the log of XWiki, where a remote user
  can have a line written, and a chat would read a link or a mention in it.

### `matrix`

A `PUT` of `{"msgtype": "m.text", "body": "…"}` to a room of a Matrix server, with the same text
as `slack`, as plain text. The file holds the URL of the room up to `/send/m.room.message`, and
the access token as a header. xinit adds a transaction of its own to each request.

```
https://matrix.example.org/_matrix/client/v3/rooms/%21abcdef%3Aexample.org/send/m.room.message
Authorization: Bearer <access token>
```

The room id is written as a URL takes it: `%21` for `!`, `%3A` for `:`.

## What xinit prints

`xinit watch --format json` has a `notification` member in `watch`: `null`, or
`{"event": "<event>", "mail": "<what became of the mail>", "webhook": "<and of the request>"}`.
`xinit report --send --format json` has `mail` and `webhook`.

| `mail`, `webhook` | Meaning |
|---|---|
| `off` | `MAIL` is empty; there is no file for a webhook |
| `sent` | the server took it |
| `held` | the same was sent less than `NOTIFY_REPEAT` ago |
| `failed` | it could not be sent |

Exit codes: a mail or a webhook that fails does not change the one of `xinit watch`.
`xinit report --send` and `xinit notify crash` exit 3 when one of them could not be sent.
