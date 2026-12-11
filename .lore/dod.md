# Definition of Done

> Runs that were killed before writing their usage (cost that shows nowhere). Metric: `agent_runs_killed_without_usage_total`. Counter, label `reason` (timeout, oom, evicted, cancelled). Recorded when: The controller sees a run's pod end without a usage report.

**Strategy: `direct`** — `HttpKubeClient`, `reconcileAgent`, `recordRunEffect`, and `renderMetrics` (served on `/metrics` by `health.d`) already form the live reconcile-to-Prometheus path, so the acceptance tests seed Kubernetes Job/Pod/log payloads over HTTP and assert directly on the rendered Prometheus exposition text.

The red bar is CI's to show (`dub`/`dmd` are not installed in this pod): the `build-test` job in `.github/workflows/ci.yml` runs `make test` (`dub test :controller`).

## Done when these pass

- [ ] **OOM-killed run pod without a usage report increments `agent_runs_killed_without_usage_total{reason="oom"}`** — seeds a failed Job and `OOMKilled` Pod whose log lacks a usage report and asserts `# TYPE agent_runs_killed_without_usage_total counter` and `agent_runs_killed_without_usage_total{reason="oom"} 1` appear in `renderMetrics()`.
  `packages/controller/source/killed_without_usage.acceptance.test.d`

- [ ] **Timed-out and evicted run pods without usage reports increment `agent_runs_killed_without_usage_total` by `reason`** — seeds a `DeadlineExceeded` Job/Pod and an `Evicted` Pod without usage reports and asserts `reason="timeout"` and `reason="evicted"` series appear with count `1`.
  `packages/controller/source/killed_without_usage.acceptance.test.d`

- [ ] **Run pod that wrote its usage report before being killed does not increment `agent_runs_killed_without_usage_total`** — seeds an `OOMKilled` Pod whose log already emitted a `result` usage event and asserts the killed-without-usage series is not emitted.
  `packages/controller/source/killed_without_usage.acceptance.test.d`

## Facets

- [x] Detect whether a run's pod log already contains a usage report (Claude `result`/`usage`/`total_cost_usd` or token event, Codex `turn.completed` with `usage`, Gemini `result` with `stats`).
- [x] Capture the pod's `OOMKilled` / `Evicted` kill reason in `HttpKubeClient.podResult` -> `PodResult.killReason` -> `JobOutcome.killReason`.
- [x] Carry the kill reason (plus `DeadlineExceeded` Job reason / exit `124` as timeout) from `JobOutcome` into `Decision`/`ReconcileEffect`.
- [ ] Handle `cancelled` runs killed without a usage report (preempted via `Replace` or deleted/SIGTERM-cancelled while running) and add unit coverage for the cancellation path.
- [ ] Register and increment `agent_runs_killed_without_usage_total{reason=...}` in `packages/controller/source/metrics.d` and `packages/controller/source/runmetrics.d` when a run's pod ends killed without usage.

## Out of scope

- Recording token or dollar cost amounts from usage reports that were written.
- Adding new CRDs, CRD fields, or Kubernetes RBAC permissions beyond existing pod/job reads.
