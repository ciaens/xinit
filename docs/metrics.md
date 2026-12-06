# Metrics

What xinit gives Prometheus, and how. The code is `lib/xinit/metrics.sh`.

```bash
xinit check --format prom
```

- `xinit check --format prom` prints the results of the checks in the text format of
  Prometheus. It writes nothing, and its exit code is the overall status, as in the other
  formats.
- With `PROM_TEXTFILE_DIR` set, `xinit watch` writes them after each run in
  `<PROM_TEXTFILE_DIR>/xinit-<instance>.prom`, with what it knows itself. The textfile collector
  of node_exporter serves the files of its directory that end with `.prom`.

| Key | Default | Meaning |
|---|---|---|
| `PROM_TEXTFILE_DIR` | | the directory the textfile collector reads. Empty: no file |

With the Debian package `prometheus-node-exporter`, that directory is
`/var/lib/prometheus/node-exporter`. Elsewhere it is the one given to node_exporter with
`--collector.textfile.directory`. Grafana Alloy has the same collector in
`prometheus.exporter.unix`: the directory is the one of its `textfile` block, which has no
default.

## With `xinit setup`

The periodic job is not root, and the directory of the collector usually is root's: the job
cannot write there. So `xinit setup`, when `PROM_TEXTFILE_DIR` is set:
- gives the job a directory of its own, `/var/cache/xinit`, which systemd creates
  (`CacheDirectory=`), and has it write `xinit-<instance>.prom` there;
- starts one run of the job, so that the file exists;
- makes the link `<PROM_TEXTFILE_DIR>/xinit-<instance>.prom` to that file. The collector
  follows it. `xinit setup --undo` removes it, and leaves the last file in `/var/cache/xinit`.

Root makes that link only in a directory that root alone can write in, named without `..`. For
another one, setup
makes none and prints the command to do it: `ln -s /var/cache/xinit/xinit-<instance>.prom
<PROM_TEXTFILE_DIR>/`. The link takes the place of a file that `xinit watch` wrote there
under that name, when root ran it before the setup.

The collector reports a link that leads to nothing as an error
(`node_textfile_scrape_error`): this is why the job runs before the link is made. The link was
tried with node_exporter 1.5 and 1.9, not with Alloy itself.

## The metrics

Each one is a gauge with the label `xinit_instance`, the instance. The label is not `instance`:
Prometheus gives that name to the host it reads from.

| Metric | Value |
|---|---|
| `xinit_status` | the overall status: 0 ok, 1 warn, 2 crit, 3 unknown |
| `xinit_check_status` | the status of one check, with the label `check` |
| `xinit_<check>_<metric>` | each metric of a check that is a number ([checks.md](checks.md)) |

The metrics of the checks are `xinit_http_code`, `xinit_http_time_seconds`,
`xinit_process_uptime_seconds`, `xinit_process_restarts`, `xinit_disk_free_percent`,
`xinit_disk_free_bytes`, `xinit_disk_inodes_free_percent`, `xinit_oom_heap_errors` and
`xinit_oom_kernel_kills`. A check that could not measure has no sample for that run.

In the file of `xinit watch` only:

| Metric | Value |
|---|---|
| `xinit_watch_last_run_timestamp_seconds` | when the run was, in seconds since 1970 |
| `xinit_watch_failures` | the runs in a row in which a check of `ACT_ON` failed |
| `xinit_watch_restarts` | the restarts by xinit within `MAX_RESTARTS_WINDOW` |
| `xinit_watch_last_restart_timestamp_seconds` | when xinit last restarted XWiki; 0 when it never did |
| `xinit_watch_maintenance` | 1 while a maintenance is on, else 0 |

```
# HELP xinit_check_status The status of a check: 0 ok, 1 warn, 2 crit, 3 unknown.
# TYPE xinit_check_status gauge
xinit_check_status{xinit_instance="default",check="http"} 2
# HELP xinit_http_time_seconds The time_seconds of the http check.
# TYPE xinit_http_time_seconds gauge
xinit_http_time_seconds{xinit_instance="default"} 5.001234
```

## The file

- **It says what the run saw and decided**, and is written before the run acts: a restart of
  that run is already counted, and the statuses are those that led to it.
- **It is written under another name, then renamed**: the collector never reads half a file.
  It is readable by everyone (0644): the collector runs as another user, and the metrics hold
  no secret.
- **The user who runs `xinit watch` has to be able to write in the directory.** Root does not
  write in a directory that belongs to another user.
- **A file that cannot be written stops nothing.** The system log says
  `metrics not written`, with the reason, once and not at each run, then
  `metrics written again`. `xinit watch --format json` has `metrics`: `off`, `written` or
  `failed`.
- **No file is written** by a dry run, by a run that found the lock taken, or when there is no
  installation. The file then gets old, which `xinit_watch_last_run_timestamp_seconds` shows.

## Alerts

What a rule can be built on, for example:

```yaml
- alert: XWikiDown
  expr: xinit_check_status{check="http"} == 2
  for: 5m
- alert: XinitNotRunning
  expr: time() - xinit_watch_last_run_timestamp_seconds > 600
- alert: XWikiRestartedByXinit
  expr: changes(xinit_watch_last_restart_timestamp_seconds[15m]) > 0
```
