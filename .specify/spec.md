# System Specification — ai-agent-subsystem

## Overview

The ai-agent-subsystem is a Kubernetes-native platform for running autonomous AI coding agents as
first-class cluster resources. Users describe the work to be done, select an agent runtime, and
launch a run — a reconciling controller handles lifecycle management. Kubernetes is the single source
of truth: a run *is* a CRD resource, and its result lives on that resource's `status` field.

The system is a statically linked D monorepo producing three runtime binaries plus a shared library.
It has no runtime dependencies beyond a Kubernetes cluster.

## Key Capabilities

- **Declarative agent execution**: Define agents, runtimes, and runs as YAML — no custom tooling
  needed beyond `kubectl`. ([validated by TestEveryExampleManifestDecodesStrictly](packages/agent-contracts-go/types_test.go#L17))
- **Controller-reconciled lifecycle**: A leader-elected controller watches `Agent` resources, creates
  Kubernetes Jobs for each run, supervises them, patches status on completion, and prunes old runs.
- **Injected agent toolchain**: The agent CLI (Claude Code or compatible) is injected at runtime via
  an init container — Stations only need a glibc-based base image.
- **Secure by default**: Non-root (UID 1000), read-only root filesystem, all capabilities dropped,
  NetworkPolicy-restricted, cosign-signed images with SLSA provenance and SPDX SBOMs.
- **Published TypeScript contracts**: The `@re-cinq/agent-contracts` npm package exposes typed
  Kubernetes client wrappers generated directly from the D source — types cannot drift. ([validated by addresses agents.re-cinq.com/v1beta1](packages/agent-contracts/src/client.test.ts#L28))
- **One-command install**: A single `kubectl apply -f install.yaml` brings up the full subsystem
  (CRDs, RBAC, NetworkPolicy, controller) with digest-pinned images.

## Core Data Model

Three Custom Resources form a reference chain: ([validated by TestEveryExampleManifestDecodesStrictly](packages/agent-contracts-go/types_test.go#L17))

```
AgentDefinition  →  Station  →  Agent  →  Job → Pod
```

### AgentDefinition

The recipe. Declares: prompt template, model provider and parameters, allowed tools, tool
permissions (file paths, network, shell commands), and output sinks. ([validated by TestEveryExampleManifestDecodesStrictly](packages/agent-contracts-go/types_test.go#L17)) Multiple Stations may reference
one AgentDefinition.

### Station

The runtime. Holds: a reference to an AgentDefinition, a Pod template (image, env, resource limits),
and run-history retention limits. ([validated by TestEveryExampleManifestDecodesStrictly](packages/agent-contracts-go/types_test.go#L17)) Stations are reusable; multiple Agent runs share a Station.

### Agent

One run. Holds: a reference to a Station, per-run parameter overrides (prompt variables), the run's own wiring, and a
lifecycle `status` (phase, start/end time, output tail). ([validated by TestDeepCopyLeavesTheOriginalUntouched](packages/agent-contracts-go/types_test.go#L63)) The controller creates a Job per Agent and
patches status as the Job progresses. The output tail is bounded by `MAX_OUTPUT_BYTES` (default
256 KiB) to stay under etcd's per-object limit. ([validated by succeeded batch poll with maxOutputBytes 64 keeps only the last 64 bytes of the output](packages/agentcore/source/agentcore/reconcile/reconcile_driver.d#L1765))

The recipe is reusable; what belongs to a single run is given on the Agent. `Agent.spec` takes
optional `repos`, `conversation`, `output` (`sinks`, `select`, `watch`), `secrets` and `env`. ([validated by an Agent that sets none of the per-run fields runs the recipe unchanged](packages/agentcore/source/agentcore/kube/jobspec.d#L2452))
Before it builds the Job, the controller lays the Agent's values over its AgentDefinition's, and a value the Agent sets wins over the recipe's. ([validated by an Agent's repos replace the recipe's repos](packages/agentcore/source/agentcore/kube/jobspec.d#L2464))
An Agent's `repos`, `output.sinks` and `output.select` replace the recipe's; its `conversation`
replaces each field it sets; its `secrets`, `env` and `output.watch` replace the recipe's entry of the
same name (`event` for a watch) and add the rest. ([validated by an Agent's secrets and env replace the recipe's entries of the same name and add the others](packages/agentcore/source/agentcore/kube/jobspec.d#L2522))
An Agent that sets none of these runs the recipe unchanged, ([validated by an Agent that sets none of the per-run fields runs the recipe unchanged](packages/agentcore/source/agentcore/kube/jobspec.d#L2452))
and two Agents sharing one AgentDefinition get Jobs with their own values. ([validated by two Agents sharing one AgentDefinition get Jobs with their own repos, conversation, output, secrets and env](packages/agentcore/source/agentcore/kube/jobspec.d#L2554))
Before it acts on a Pending Agent, the controller labels it with its Station
(`agents.re-cinq.com/station`) and AgentDefinition (`agents.re-cinq.com/agent-definition`) and acts on the
next reconcile, so the Agents still using a recipe can be listed before it is deleted. ([validated by an unlabelled Pending Agent of Station stn is labelled stn/def and starts nothing yet](packages/agentcore/source/agentcore/reconcile/reconcile_driver.d#L886))

A recipe may name a `modelFallback`, a second model id next to `model`, and an Agent may name its own, which wins. ([validated by an Agent's modelFallback gemini-3-pro replaces the recipe's claude-haiku-4-5](packages/agentcore/source/agentcore/kube/jobspec.d#L2061))
When a Running Agent's Job fails because its agent CLI failed, the controller starts a second Job, named apart from the first, on the fallback model, and sets `status.modelFallback` without changing `startedAt`. ([validated by a Running run whose agent CLI failed with exit 42 restarts on the definition's modelFallback claude-haiku-4-5](packages/agentcore/source/agentcore/reconcile/reconcile_driver.d#L1354)) ([validated by an Agent whose status.modelFallback is true runs on claude-haiku-4-5 in a Job named apart from the first](packages/agentcore/source/agentcore/kube/jobspec.d#L2078)) ([validated by a model fallback start patches Running, modelFallback and the fallback job name, keeping startedAt untouched](packages/agentcore/source/agentcore/kube/jsonbody.d#L336))
The second run is an ordinary run on the fallback model's vendor, ([validated by a fallback run on gemini-3.1-pro-preview, from a claude-sonnet-4-6 recipe, runs the gemini CLI](packages/agentcore/source/agentcore/kube/jobspec.d#L2108)) under the first Job's disruption budget, ([validated by after the restart of run-6 the disruption budget still carries the first Job's name](packages/agentcore/source/agentcore/reconcile/reconcile_driver.d#L1440)) and its result is the Agent's. ([validated by a fallback run that succeeds ends Succeeded with that Job's name and log](packages/agentcore/source/agentcore/reconcile/reconcile_driver.d#L1455)) ([validated by a fallback run whose status lost its jobName is observed under the "-fallback" Job's name](packages/agentcore/source/agentcore/reconcile/reconcile_driver.d#L1611))
The agent CLI failed when the `agent` container exited with a code from 1 to 127 other than 124; a deadline, a signal and a container that never ran are not the CLI failing. ([validated by exits 1 and 42 are the agent CLI failing; 0, 124, 137, 143 and a Job deadline are not](packages/agentcore/source/agentcore/reconcile/reconcile.d#L209)) ([validated by exit codes 241, 247 and 130 are the agent dying from a signal](packages/agentcore/source/agentcore/reconcile/reconcile.d#L225))
An exit code above 127 that the agent CLI chose itself, as gemini-cli does with the HTTP status of a refused model call, is reported as 1 by the supervisor, so it is the CLI failing; ([validated by exits 144, 173, 244 and 247 of the agent's own are reported as 1](packages/supervisor/source/supervise.d#L635)) a signal's code is reported unchanged. ([validated by exits 130, 137 and 143 and the wait statuses -9 and -15 are reported unchanged](packages/supervisor/source/supervise.d#L643))
The run restarts once: a run with no `modelFallback`, a failed fallback run, a deadline, an agent that never ran and a deleted Station all end `Failed` with no second Job. ([validated by a failed Running run does not restart when there is no modelFallback, the fallback run itself failed, a deadline fired, the agent never ran, or the Station is gone](packages/agentcore/source/agentcore/reconcile/reconcile_driver.d#L1374))
For a batch run, `modelFallback` applies to the Job a timed-out batch fell back to, ([validated by fallen-back batch agent whose Job's agent CLI failed with exit 42 restarts on its modelFallback](packages/agentcore/source/agentcore/reconcile/reconcile_driver.d#L1824)) never to the batch request, ([validated by running claude batch agent with a modelFallback whose poll errored patches Failed and starts no Job](packages/agentcore/source/agentcore/reconcile/reconcile_driver.d#L1715)) and the batch is still cleaned up at the vendor it was submitted to. ([validated by failed claude batch Agent that restarted on a gemini modelFallback cleans up msgbatch_1 at the claude provider](packages/agentcore/source/agentcore/reconcile/reconcile_driver.d#L1980))
A `modelFallback` that could never run fails the Agent while it is Pending: with realtime execution, whether the recipe or the Agent names it, ([validated by a realtime definition with a modelFallback returns the not-applicable reason](packages/agentcore/source/agentcore/crds/agent_definition_spec.d#L230)) ([validated by pending realtime agent whose own spec.modelFallback is claude-haiku-4-5 goes Failed with no Job](packages/agentcore/source/agentcore/reconcile/reconcile_driver.d#L2625)) and when the fallback model's vendor cannot run the recipe's MCP servers. ([validated by a claude definition whose codex modelFallback cannot run its sse mcp server fails Pending naming modelFallback, no Job](packages/agentcore/source/agentcore/reconcile/reconcile_driver.d#L1105))

## Component Architecture

| Component | Role |
| --- | --- |
| `agentcore` | Shared library: CRD type definitions, Kubernetes HTTP client, reconcile state machine, prompt templating, Job builder |
| `controller` | Kubernetes operator; runs with 2 replicas (HA), leader-elected via Lease; reconciles Agents into Jobs |
| `initializer` | Init container for each run Pod; clones repos and installs the agent CLI before the agent process starts |
| `supervisor` | Sidecar/main process inside each run Pod; supervises the agent process and streams its output back to the controller |
| `crdgen` | Dev/CI tool: generates `deploy/crds/*.yaml` from annotated agentcore structs |
| `tsgen` | Dev/CI tool: generates `packages/agent-contracts/src/types.generated.ts` from agentcore structs |

## User Roles

| Role | Interaction |
| --- | --- |
| **Platform engineer** | Installs and upgrades the subsystem; manages cluster RBAC, secrets, NetworkPolicy |
| **Agent author** | Authors `AgentDefinition` and `Station` manifests (recipes and runtimes) |
| **Agent user** | Creates `Agent` resources (individual runs) and reads `status.output` |
| **Operator** | Monitors controller logs and Prometheus metrics; manages run pruning via Station retention settings |

## Business Rules

- An Agent run is immutable once created; the controller owns its lifecycle.
- Only the leader replica reconciles; standby replicas take over within the Lease duration on leader failure.
- `status.output` is truncated to the last `MAX_OUTPUT_BYTES` (default 256 KiB); the full log is available in the Job's Pod logs. ([validated by succeeded batch poll with maxOutputBytes 64 keeps only the last 64 bytes of the output](packages/agentcore/source/agentcore/reconcile/reconcile_driver.d#L1765))
- Generated files (`deploy/crds/`, `packages/agent-contracts/src/types.generated.ts`) must never be edited directly; CI enforces this with a drift check.
- Every tagged release pins image digests in `deploy/` — floating tags are never used in production manifests.
- The TypeScript contracts package enforces 100% test coverage on its hand-written logic (vitest gate in CI).

## Success Metrics

- Controller reconcile loop completes without errors for all `Agent` resources in the `ai-agents` namespace.
- `make test build drift itest` passes locally and in CI on every PR.
- Installed release is reproducible via `kubectl apply -f install.yaml` with cosign-verifiable digest-pinned images.
- `@re-cinq/agent-contracts` npm package publishes on each release with version matching the git tag.
- Documentation site builds and deploys to GitHub Pages on every push to `main`.
