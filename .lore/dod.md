# Definition of Done

> Metric: `agent_cost_usd_total`. Counter, label `model`. Recorded when: The agent CLI's final usage report of a run; a run with no cost reported records nothing (unknown is not zero). Done when: the series appears on the service's `/metrics`, and a test asserts its Prometheus text for a seeded event.

**Strategy: `direct`** — `runmetrics.recordRunEffect` already processes `ReconcileEffect` (including `Decision(ActionKind.complete, ...)` with the run's CLI output) and `metrics.renderMetrics()` renders the Prometheus text served on `/metrics` by `packages/controller/source/health.d`.

Note: The D toolchain (`dub` / `dmd`) is not installed in this pod, so the red bar is CI's to show; the `build-test` job in `.github/workflows/ci.yml` (`make test`, which runs `dub test :controller`) and the `d-tests` job in `.github/workflows/lore-tests.yml` run these tests on push.

## Done when these pass

- [ ] **completed runs with CLI usage reports record agent_cost_usd_total per model and accumulate across runs** — asserts `# TYPE agent_cost_usd_total counter` and per-model cumulative USD totals in `renderMetrics()` for seeded Claude `result` events with `modelUsage.*.costUSD`
  `packages/controller/source/agent_cost_usd_total.acceptance.test.d`

- [ ] **completed runs with no cost reported record nothing for agent_cost_usd_total** — asserts Gemini, Codex, empty output, and `modelUsage` without `costUSD` emit no `agent_cost_usd_total` series
  `packages/controller/source/agent_cost_usd_total.acceptance.test.d`

## Facets

- [x] Escape `\`, `"` and newline in the `model` label so CLI output cannot inject series (test-gaps item 1)
- [x] Refuse negative or non-finite costUSD (test-gaps item 2)
- [x] Record only the last `result` line (test-gaps item 3)

- [x] Add an additive floating-point counter helper (`recordAgentCost(string model, double usd)`) in `packages/controller/source/metrics.d` for `agent_cost_usd_total`
- [x] Parse the final usage report (`type == "result"`, `modelUsage.<model>.costUSD`) from completed run output in `packages/controller/source/runmetrics.d` and record each model's cost when present (skipping when absent so unknown is never recorded as zero)
- [x] Verify `/metrics` (`health.d`) exposes the updated `renderMetrics()` output and unit tests cover edge cases (malformed lines, non-object `modelUsage`, failed runs with usage reports)

- [x] Refuse model names containing a line break (acceptance injection test still red in CI with escaping alone)

## Out of scope

- Estimating or calculating cost from token counts for CLIs that do not report cost (such as Gemini or Codex)
- Modifying batch cost pricing (`packages/agentcore/source/agentcore/batch/pricing.d`) or token usage metrics (`agent_tokens_total`)
- Changing the `/metrics` HTTP route or Prometheus scrape configuration
