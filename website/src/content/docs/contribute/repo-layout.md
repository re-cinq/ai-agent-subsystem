---
title: Repository layout
description: "How the D monorepo is organized: three binaries and a shared library."
---

The repository is a single **dub** monorepo (root `dub.json` with `targetType: none`; every
sub-package lives under `packages/`): reusable code in a shared library, thin executables on top.

```
ai-agent-subsystem/
├── Makefile                       # the task surface: build, test, itest, ctest, regen, drift
├── dub.json                       # root: targetType none, lists the sub-packages
├── packages/
│   ├── agentcore/                 # shared library
│   │   ├── testdata/              # recorded CLI event streams and batch API responses (fixtures)
│   │   └── source/agentcore/      # one folder per domain (no package.d):
│   │       ├── crds/              #   CR types + schema (UDAs)
│   │       ├── reconcile/         #   decide() state machine, driver, pruning, concurrency
│   │       ├── kube/              #   KubeClient, Job builder, JSON bodies, bundle paths
│   │       ├── vendors/           #   agent adapters + installers (claude/codex/gemini/opencode/pi/exec)
│   │       ├── tools/             #   init-container tools (supervisor/git/agent/skills/conversation)
│   │       ├── pkgmanager/        #   apt/dnf/apk detection + bootstrap
│   │       ├── batch/             #   batch providers (anthropic, gemini, openai), result -> CLI event translation
│   │       ├── models/            #   ModelCatalog refresh: vendor list-models calls (listing.d), status build (catalog.d)
│   │       ├── output/            #   event wrapping, sinks, lifecycle, output.select, file events, event contract
│   │       └── core/              #   types, env names, exec, prompt, log, vendor routing (vendor.d)
│   ├── controller/                # binary: the operator (batchhttp.d: HTTPS transport for the vendor APIs;
│   │                              #   catalogloop.d: leader-only ModelCatalog refresh)
│   ├── initializer/               # binary: the in-pod init container (ai-agent-init)
│   ├── supervisor/                # binary: the in-pod supervisor
│   ├── crdgen/                    # dev/CI tool: generates deploy/crds from the structs
│   ├── tsgen/                     # dev/CI tool: generates every client's contract types from the structs
│   ├── agent-contracts/           # the published @re-cinq/agent-contracts npm package
│   ├── agent-contracts-go/        # the Go contracts module
│   ├── agent-contracts-java/      # the com.re-cinq:agent-contracts Java library (GitHub Packages)
│   ├── agent-contracts-python/    # the re-cinq-agent-contracts Python package (PyPI)
│   ├── agent-contracts-rust/      # the agent-contracts Rust crate (git dependency)
│   ├── agent-contracts-dotnet/    # the ReCinq.AgentContracts .NET package (GitHub Packages)
│   ├── mockagent/                 # test-only: configurable mock agent (ai-agent-mock)
│   └── itest/                     # test-only: supervisor integration suite (ai-agent-itest)
├── deploy/                        # CRDs (generated), RBAC, NetworkPolicy, controller manifest
├── examples/                      # worked recipes + an example notification listener
├── scripts/                       # drift/version checks + the integration and container test tiers
│   └── container/                 # init-container test image + cross-distro runner
└── website/                       # this documentation site (Astro Starlight)
```

Unit tests live inline in the `agentcore` modules as D `unittest` blocks (`make test`); the
supervisor's end-to-end behaviour is covered by an integration suite (`make itest`) that runs the
real binary against the `mockagent`. `make help` lists every target; see
[Building](./building.md) for what each tier covers.

## Mapping to the concepts

| Artifact | Produced by | Documented in |
| --- | --- | --- |
| `agentcore` (lib) | `packages/agentcore/` | [Architecture](../concepts/architecture.md) |
| `ai-agent-controller` | `packages/controller/` | [Controller lifecycle](../concepts/controller-lifecycle.md) |
| `ai-agent-init` | `packages/initializer/` | [Agent runtime](../concepts/agent-runtime.md) |
| `ai-agent-supervisor` | `packages/supervisor/` | [Agent runtime](../concepts/agent-runtime.md) |
| `ai-agent-crdgen` | `packages/crdgen/` | dev tool, generates `deploy/crds` |
| `ai-agent-tsgen` | `packages/tsgen/` | dev tool, generates the TS, Go, Java, Python, Rust and C# contract types |
| CRDs / RBAC | `deploy/` | [Reference](../reference/crd-agent.md) |

:::note
The controller, initializer, and supervisor are implemented and covered by unit + integration
tests; `crdgen`/`tsgen` generate `deploy/crds` and the contract types for all six client languages
from the annotated model, all gated against drift in CI. See the [roadmap](./roadmap.md) for direction.
:::
