# Test fixtures

Real files and command outputs copied from the test images (`tests/env/`). The unit tests use them
as inputs.

```bash
tests/fixtures/collect.sh                  # every variant with a local image
```

```bash
tests/fixtures/collect.sh xjetty-pgsql     # one variant
```

`collect.sh` starts a disposable container for each variant and rebuilds
`tests/fixtures/<variant>/` from it. Run it again when a new XWiki version changes these files.

## Layout

- One directory per image variant. It mirrors the instance's file system, so a test can point
  xinit at it as an alternative root.
- Files keep their path: `etc/xwiki/hibernate.cfg.xml`.
- Command outputs are in `cmd/`:

| File | Command |
|---|---|
| `systemctl-show-<unit>.txt` | `systemctl show <unit>`, with XWiki running |
| `systemctl-cat-<unit>.txt` | `systemctl cat <unit>` |
| `dpkg-query.txt` | `dpkg-query -W` of `xwiki*` and `tomcat*`: package, version, status |
| `ps-unit-user.txt` | `ps -o pid,ppid,user,comm` of the unit's user |
| `proc-1-comm.txt` | `/proc/1/comm` |
| `systemd-detect-virt.txt` | `systemd-detect-virt --container` |

## The official image

`docker-postgres-tomcat/` comes from the official image of XWiki (`xwiki:lts-postgres-tomcat`),
not from a test image: a container without systemd, whose first process is the JVM. It has the
same layout, with the files of `/usr/local/tomcat`. `cmd/ps-unit-user.txt` lists every process
of the container, and `cmd/commands.txt` the commands it has among those xinit may use (none).

## What differs from the instance

- The database password in `hibernate.cfg.xml` is replaced by `REDACTED`. `collect.sh` then checks
  the real one appears nowhere.
- `extension.xed` is cut after its header. The full file lists every bundled extension (about
  300 KB), and only the header is read.
- A symbolic link is replaced by the file it points to. The packages link Tomcat's context file
  `Catalina/localhost/xwiki.xml` to `/etc/xwiki/xwiki-tomcatN.xml`.

## Log file

`logfile/heap-oom-xwiki-log.txt` is the `xwiki.log` of the official image started with a heap of 104 MB:
XWiki logged one `OutOfMemoryError` as the cause of an error, then the JVM ended. What the JVM
printed itself about it is not in that file: it went to the output of the container.

## jattach

`jattach/threaddump.txt` is what `jattach <pid> threaddump` printed for the JVM of the official
image, from a sidecar, cut to its first twelve threads.

## Journal

`journal/` holds journal lines of real events, as `journalctl -o cat` prints them: a heap
`OutOfMemoryError`, a kill by the kernel's OOM killer, and the start and end of a thread dump
(`kill -3`). They were copied by hand from a test container. The kill by the kernel comes three
times: on cgroup v1 (`kernel-oom-system.txt`), on cgroup v2 with systemd 252
(`kernel-oom-cgroup2-system.txt`), and with systemd 259, which words it differently
(`kernel-oom-systemd259-system.txt`). The last two come from the log of a CI run.
