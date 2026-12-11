# Definition of Done

> **Metric:** `agent_pod_cpu_seconds_total / agent_pod_memory_byte_seconds_total`. Counters, label `model`; cost is a recording rule that multiplies them by a rate.
> **Recorded when:** A run's pod ends; CPU and memory requests times its duration.
> **Done when:** the series appears on the service's `/metrics`, and a test asserts its Prometheus text for a seeded event.

**Strategy: `direct`** — `reconcileAgent` in `agentcore.reconcile.reconcile_driver` drives terminal pod transitions over the `KubeClient` seam, `runmetrics.recordRunEffect` turns each reconcile effect into `metrics` updates, and `metrics.renderMetrics` produces the Prometheus text served on `/metrics` by `health.d`.

The red bar is CI's to show because this pod has no D toolchain (`dub`/`dmd` are not installed). The CI jobs `build-test` (`.github/workflows/ci.yml`, running `make test` -> `dub test :controller`) and `d-tests` (`.github/workflows/lore-tests.yml`) run these tests on every push.

## Done when these pass

- [ ] **completed run pods record CPU-seconds and memory-byte-seconds counters by resolved model on /metrics** — `reconcileAgent` + `recordRunEffect` records `agent_pod_cpu_seconds_total` and `agent_pod_memory_byte_seconds_total` counters labelled with `model` (from `AgentDefinition.spec.model` or `Agent.spec.model` override) equal to CPU and memory requests times run duration, accumulating across runs.
  `packages/controller/source/agent_pod_compute.acceptance.test.d`

- [ ] **failed run pods still record compute, while runs that never ran a pod do not** — a failed pod increments both counters for its model, whereas a `failMissingRef` Pending failure and a pure `Execution.batch` completion without a pod do not emit pod compute series.
  `packages/controller/source/agent_pod_compute.acceptance.test.d`

## Facets

- [x] Add counter recording helpers for `agent_pod_cpu_seconds_total` and `agent_pod_memory_byte_seconds_total` (labelled by sanitized `model`) in `packages/controller/source/metrics.d`.
- [x] Parse Kubernetes CPU (millicores/cores) and memory (binary Ki/Mi/Gi/Ti and decimal K/M/G/T) request quantities from the run's pod/template resources (including `agentResources()` defaults when omitted).
- [x] Read the agent container's requests from the Station template, falling back to the `agentResources()` defaults, using `agentcore.kube.quantity` (parsers done).
- [x] Resolve the effective `model` (via `runRecipe`) and pod resource requests in `reconcileAgent` (`packages/agentcore/source/agentcore/reconcile/reconcile_driver.d`) when a run's pod ends, carrying them on `ReconcileEffect`.
- [x] Record `agent_pod_cpu_seconds_total` and `agent_pod_memory_byte_seconds_total` in `packages/controller/source/runmetrics.d` (`recordRunEffect`) using `secondsBetween(agent.status.startedAt, now)` only for runs that actually ran a pod.
- [x] Escape the `model` label value (backslash, quote, newline) in `recordPodCompute` (test-gaps item 1; unittest in `metrics.d`).

- [x] A run whose duration is not positive and finite records no pod compute (test-gaps item 1).
- [x] `parseCpuCores` / `parseMemoryBytes` return 0 for negative, NaN or infinite quantities (test-gaps item 2; unittest in `quantity.d`).

## Out of scope

- Prometheus recording rules multiplying `agent_pod_cpu_seconds_total` and `agent_pod_memory_byte_seconds_total` by cluster cost rates.
- Pure batch runs that complete without falling back to a pod.
- Token/API cost metrics (`agent_cost_usd_total`).
