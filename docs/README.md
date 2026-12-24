# Xinit documentation

- [DESIGN.md](DESIGN.md): target architecture of Xinit 2 (proposal).
- [ROADMAP.md](ROADMAP.md): phases, what was added to the initial request, and the Jira mapping.
  - [Phase 0 — Foundations](phases/phase-0-foundations.md)
  - [Phase 1 — Detection and read-only checks](phases/phase-1-detect-and-check.md)
  - [Phase 2 — Acting safely](phases/phase-2-act.md)
  - [Phase 3 — Diagnostics and notifications](phases/phase-3-diagnose-and-notify.md)
  - [Phase 4 — Containers](phases/phase-4-containers.md)
  - [Phase 5 — Service hardening](phases/phase-5-security.md)
  - [Phase 6 — Packaging, migration, release](phases/phase-6-packaging-and-migration.md)
- [checks.md](checks.md): reference of `xinit layout` and `xinit check`: layout keys, statuses,
  reasons and metrics of each check. The configuration keys are in
  [`../etc/xinit.conf.example`](../etc/xinit.conf.example).
- [containers.md](containers.md): xinit with XWiki in Docker or Kubernetes: the health check of
  a container, the report, and xinit in a container beside XWiki, with a compose example,
  and an example for Kubernetes that is not supported yet.
- [acting.md](acting.md): reference of `xinit setup` (the systemd units), `xinit watch` (the
  restart policy) and `xinit maint`, and of the state and lock of an instance.
- [reporting.md](reporting.md): reference of `xinit report`: what the diagnostics archive holds,
  what its summary says of the thread dumps, and how secrets are kept out.
- [notifications.md](notifications.md): reference of the notifications: the events, the fields
  of the entries in the system log, the mail and the webhook.
- [metrics.md](metrics.md): reference of the metrics for Prometheus: `xinit check --format prom`
  and the file that `xinit watch` writes.
- [../CLAUDE.md](../CLAUDE.md): working rules for agents (commands, conventions, pitfalls).
- [test-env.md](test-env.md): disposable, pre-provisioned XWiki instances for tests.
- [TESTING.md](TESTING.md): how to run the tests (`tests/run.sh`), the agent procedure, the fault
  library and the scenario catalogue.
