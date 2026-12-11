# Definition of Done

> **Metric:** `agent_tokens_total`. Counter, labels `model`, `reasoning`, `direction` (in, out, cache_read, cache_write). **Recorded when:** The agent CLI's final usage report of a run. **Done when:** the series appears on the service's `/metrics`, and a test asserts its Prometheus text for a seeded event.

**Strategy: `direct`** — `watchpoll.d` already routes every completed run (`ActionKind.complete`, carrying the CLI output tail in `effect.decision.output`) into `recordRunEffect` (`packages/controller/source/runmetrics.d`), which records into the Prometheus registry in `packages/controller/source/metrics.d` served at `/metrics` by `packages/controller/source/health.d`.

The red bar is CI's to show (this pod has no D toolchain): CI job `build-test` in `.github/workflows/ci.yml` (`make test`, running `dub test :controller`) and `d-tests` in `.github/workflows/lore-tests.yml` run these tests.

## Done when these pass

- [ ] **Claude CLI final usage report on pod completion records agent_tokens_total and accumulates across runs** — wrapped `result` usage (`modelUsage`) records `in`, `out`, and `cache_write` under `agent_tokens_total{model,reasoning,direction}` without double-counting intermediate `assistant` events, and increments across runs
  `packages/controller/source/agent_tokens.acceptance.test.d`

- [ ] **Bare CLI result event (batch run) records all four directions including cache_read** — unwrapped `result` usage records `in`, `out`, `cache_read`, and `cache_write`
  `packages/controller/source/agent_tokens.acceptance.test.d`

- [ ] **Gemini CLI final result usage report records agent_tokens_total per model, while non-usage reconciles emit none** — `stats.models` records `in` and `out` per model, and `startRun` or non-usage output emits no series
  `packages/controller/source/agent_tokens.acceptance.test.d`

## Facets

- [x] Add a counter increment helper in `packages/controller/source/metrics.d` that adds a token count `amount` (not just `+ 1`) and records `agent_tokens_total` with labels `model`, `reasoning`, and `direction`.
- [x] Parse the final CLI usage report from `effect.decision.output` (supporting both supervisor-wrapped `{"source":...,"event":...}` envelopes and bare CLI lines, for Claude `result`, Gemini `result`, and Codex `turn.completed`) on run completion in `packages/controller/source/runmetrics.d`.
- [x] Populate `reasoning` with a consistent default (such as `""` or `"none"`) when the recipe/CLI carries no reasoning level, and skip or handle zero-valued directions consistently.
- [ ] Update `website/src/content/docs/concepts/controller-lifecycle.md` and `CHANGELOG.md` if appropriate once tests pass.

## Out of scope

- Adding a new reasoning-level field to `AgentDefinitionSpec` or `AgentSpec` CRDs (unless already present).
- Scraping ephemeral run pods directly (run pod NetworkPolicy admits no ingress; `/metrics` lives on the controller).
- Counting intermediate `assistant` message token reports during a multi-turn run.
