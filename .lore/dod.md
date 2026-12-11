# Definition of Done

> **What it measures:** A failure caused by a missing precondition counts as infrastructure, not as a story failure.
> **Metric:** `controller_run_failures_total{reason}`. Add a `reason` label with a fixed list: `infrastructure` (image pull, OOM, eviction, egress, credentials), `timeout`, `agent`.
> **Recorded when:** The controller marks a run failed.

**Strategy: `direct`** — `HttpKubeClient`, `reconcileAgent`, `recordRunEffect`, and `startHealthServer` (`/metrics`) already exist as the controller's real entry points, so the acceptance tests exercise them directly and fail because `controller_run_failures_total` emits `kind="..."` with no `reason` label and does not classify infrastructure/timeout/agent failures.

The red bar is CI's to show (no D toolchain `dub`/`dmd` is installed in this pod); the `build-test` job in `.github/workflows/ci.yml` (`make test` / `dub test :controller`) runs these tests.

## Done when these pass

- [ ] **missing precondition failure emits reason="infrastructure" on /metrics** — Reconciling a Pending Agent whose Station is missing (404) marks the Agent `Failed` and increments `controller_run_failures_total` with `reason="infrastructure"` on `GET /metrics`.
  `packages/controller/source/controller_run_failures.acceptance.test.d`

- [ ] **pod and init infrastructure failures emit reason="infrastructure" on /metrics** — Reconciling failed Running Agents whose Pods failed due to `OOMKilled`, `ImagePullBackOff`, `Evicted`, `CreateContainerConfigError` (missing secret/credentials), or a failed `init` container before `agent` started increments `controller_run_failures_total` with `reason="infrastructure"` on `GET /metrics`.
  `packages/controller/source/controller_run_failures.acceptance.test.d`

- [ ] **timeout failures emit reason="timeout" on /metrics** — Reconciling failed Running Agents whose Job failed with `DeadlineExceeded` or whose `agent` container exited with `deadlineExitCode` (124) increments `controller_run_failures_total` with `reason="timeout"` on `GET /metrics`.
  `packages/controller/source/controller_run_failures.acceptance.test.d`

- [ ] **agent CLI failure emits reason="agent" and succeeded run records no failure on /metrics** — Reconciling a failed Running Agent whose `agent` container exited with code 42 increments `controller_run_failures_total` with `reason="agent"` on `GET /metrics`, while a `Succeeded` run increments none.
  `packages/controller/source/controller_run_failures.acceptance.test.d`

## Facets

- [ ] Add Pod failure/waiting/eviction/init-container inspection to `PodResult` / `HttpKubeClient.podResult` (tolerating 400 on `/log` when the `agent` container never started).
- [ ] (partial: missing_ref/preempted→infrastructure, other→agent; label renamed to reason) Classify failed runs into the fixed `reason` values (`infrastructure`, `timeout`, `agent`) in `agentcore`/`controller` (`failMissingRef`, GC'd Job, `OOMKilled`, `ImagePullBackOff`/`ErrImagePull`, `Evicted`, `CreateContainerConfigError`, init failure, `DeadlineExceeded`/`124`/`batchTimeoutFail`, agent failure).
- [x] Emit `reason="..."` on `controller_run_failures_total` in `metrics.d` / `runmetrics.d` only when the controller marks a run failed, and expose it on `/metrics`.
- [ ] Update existing `metrics.d` and `runmetrics.d` unit tests if label formatting changed and verify `make test build drift itest` passes in CI.

## Out of scope

- Changing `controller_runs_completed_total`, `controller_run_duration_seconds`, or other existing metrics unrelated to `controller_run_failures_total{reason}`.
- Adding cluster-side integration tests (`itest-controller.sh`) or modifying CRD schemas.
