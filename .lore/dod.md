# Definition of Done

> When an agent pod is killed for memory or evicted, the Agent ends `Failed` with `status.failureReason` holding only the Job's reason (`BackoffLimitExceeded`) and `status.exitCode` the container's code (137 after an OOM kill). Nothing says it was an OOM kill or an eviction, or what the memory limit was, so the person reading the run cannot tell a model failure from a pod that needs more memory.

**Strategy: `direct`** — `HttpKubeClient` and `reconcileAgent` already form the real HTTP-to-status-patch seam, so the acceptance tests drive `reconcileAgent` against an in-process Kubernetes API server without modifying production code. The D toolchain (`dub`/`dmd`) is absent in this pod, so the red bar is CI's to show in the `Test & build` job of `.github/workflows/ci.yml` (`make test`, running `dub test :controller`) and the `D unit tests (dub)` job of `.github/workflows/lore-tests.yml`.

## Done when these pass

- [ ] **OOMKilled agent container under 2Gi memory limit** — failed Job with `agent` container terminated as `OOMKilled` (exit 137) under `resources.limits.memory: 2Gi` patches `status.failureReason` as `OOMKilled (memory limit 2Gi); BackoffLimitExceeded` and `status.exitCode` as `137` (fails today: `failureReason` is `BackoffLimitExceeded`).
  `packages/controller/source/pod_failure_reason.acceptance.test.d`

- [ ] **Evicted pod with message** — failed Job whose pod has `status.reason: Evicted` and a `status.message` patches `status.failureReason` as `Evicted: <message>; BackoffLimitExceeded` (fails today: `failureReason` is `BackoffLimitExceeded`).
  `packages/controller/source/pod_failure_reason.acceptance.test.d`

- [ ] **Job past its deadline keeps today's failureReason** — non-regression guard: a Job failed with `DeadlineExceeded` keeps `DeadlineExceeded: Job was active longer than specified deadline` even when pod status/container termination fields are present.
  `packages/controller/source/pod_failure_reason.acceptance.test.d`

- [ ] **Pod already gone keeps today's failureReason** — non-regression guard: a failed Job whose pod is already garbage-collected keeps `BackoffLimitExceeded`.
  `packages/controller/source/pod_failure_reason.acceptance.test.d`

## Facets

- [ ] Extract `agent` container `state.terminated.reason` and `spec.containers[name="agent"].resources.limits.memory` plus pod `status.reason` and `status.message` in `HttpKubeClient.podResult` (`packages/controller/source/httpkube.d`) onto `PodResult` (`packages/agentcore/source/agentcore/kube/kubeclient.d`).
- [ ] Format pod-level termination context (`OOMKilled (memory limit <limit>)` or `Evicted: <message>`) ahead of the Job's `BackoffLimitExceeded` reason in `enrichFromPod` (`packages/agentcore/source/agentcore/reconcile/reconcile_driver.d`), leaving `DeadlineExceeded` and GC'd pods unchanged.
- [ ] Keep `agentCliFailed` unchanged so exit 137 and `DeadlineExceeded` remain non-CLI failures (already pinned in `packages/agentcore/source/agentcore/reconcile/reconcile.d`).

## Out of scope

- Floor UI/backend changes (floor passes `failureReason` through unchanged).
- Changing `agentCliFailed` semantics or model fallback triggers for exit 137 / deadlines.
- Adding new CRD fields or regenerating manifests/contracts (`make regen`).
