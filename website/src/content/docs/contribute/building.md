---
title: Building
description: Build the three binaries and the shared library with dub, and statically link the D runtime.
---

The monorepo is a single dub project; every sub-package lives under `packages/`: the `agentcore`
library, the `controller`, `initializer`, and `supervisor` executables, and the `crdgen` / `tsgen`
code generators.

## The `make` targets

A `Makefile` at the repository root is the task surface, and **CI runs these same targets** — a green
`make test build drift itest` locally reproduces the main CI job. `make help` lists them:

| Target | Does |
| --- | --- |
| `make test` | Unit tests for every package that has them. |
| `make build` | Builds all runtime and codegen binaries. |
| `make itest` | Host-level integration tests (no cluster, no docker). |
| `make itest-controller` | Controller integration tests (needs kind/minikube + docker). |
| `make ctest` | Cross-distro container tests (needs docker). |
| `make regen` | Regenerates `deploy/crds` and every contract package's types from the D model. |
| `make drift` | Fails if any generated artifact drifted from the model. |
| `make contracts` | Tests and builds the `@re-cinq/agent-contracts` npm package. |
| `make contracts-go` | Vets and tests the Go contracts module. |
| `make contracts-java` | Tests and packages the `com.re-cinq:agent-contracts` Java library (needs JDK 17+ and Maven). |
| `make contracts-python` | Tests the `re-cinq-agent-contracts` Python package in a local venv. |
| `make contracts-rust` | Format-checks, lints and tests the `agent-contracts` Rust crate. |
| `make contracts-dotnet` | Builds and tests the `ReCinq.AgentContracts` .NET package (needs the .NET 10 SDK). |
| `make docs` | Builds this documentation site. |
| `make hooks` | Installs the git pre-push hook that runs the drift checks. |

[`CONTRIBUTING.md`](https://github.com/re-cinq/ai-agent-subsystem/blob/main/CONTRIBUTING.md) covers
the pinned toolchain and the contribution workflow. The rest of this page is what the targets do
underneath, and why.

## Prerequisites

- **dub**: the D package manager and build tool.
- **A D compiler**: `dmd` works out of the box; **LDC** (`ldc2`) is used for optimized release
  builds and for fully-static (musl) builds.
- **lld**: only for LDC release and static builds, which link with `--linker=lld`. The DMD dev
  loop does not need it.
- **Node**: only for `make contracts` and `make docs` (the npm package and this site).
- **Go**: only for `make contracts-go`.
- **JDK 17+ and Maven**: only for `make contracts-java`.
- **Python 3.10+**: only for `make contracts-python`.
- **Rust (stable, rustfmt, clippy)**: only for `make contracts-rust`.
- **.NET 10 SDK**: only for `make contracts-dotnet`.

## Build

From the repository root, `make build` builds everything. Individually:

```sh
dub build :controller           # -> packages/controller/ai-agent-controller
dub build :initializer          # -> packages/initializer/ai-agent-init
dub build :supervisor           # -> packages/supervisor/ai-agent-supervisor
dub build :crdgen               # -> packages/crdgen/ai-agent-crdgen
dub build :tsgen                # -> packages/tsgen/ai-agent-tsgen
dub build :controller --build=static --compiler=ldc2   # optimized release
```

The executables depend on `ai-agent-subsystem:agentcore`, which dub resolves locally as a
sub-package, no separate install step.

## Generated artifacts

The CRD manifests and every client's types are **generated from the annotated structs** in
`packages/agentcore/source/agentcore/crds`, not hand-written. `crdgen` writes the manifests in
`deploy/crds`: it introspects the model with `describe-d` and emits OpenAPI schemas using
`open-api`'s vocabulary. `tsgen` writes the types the contract packages publish, one verb per
language: `emit` (TypeScript), `emit-go`, `emit-java`, `emit-python`, `emit-rust` and `emit-csharp`.
One model feeds all of them, so a Kubernetes schema and a caller in any of the six languages can
never disagree about a field.

```sh
make regen        # all of them, from the D model
```

To change either, edit the struct and its attributes (`@Description`, `@wire`, `@Required`,
`@Minimum`, `@PrinterColumn`, …) and regenerate. `make drift` runs both checks
(`scripts/check-crd-drift.sh` and `scripts/check-contracts-drift.sh`); each regenerates into a temp
dir and diffs against what is committed, failing if it drifted. CI runs them, and `make hooks`
installs a pre-push hook that runs them before you can push.

A third check, `scripts/check-contracts-version.sh`, runs on a `v*` tag and fails it when
any contract package's manifest does not match the tag — the published versions are committed rather
than derived (`scripts/bump-contracts-version.sh` sets them all), so without it a release PR that forgot the bump republishes an existing version and npm
rejects it with an error that reads like an auth failure.

:::note
vibe-d brings `libssl`/`libcrypto`/`libz`. The `ai-agent-crdgen` tool (via `open-api`) and the
`supervisor` (which uses vibe's HTTP client to post to output sinks) link them; the `controller` and
`initializer` stay lean (the initializer posts notifications via the `curl` CLI, so it needs no HTTP
library).
:::

## Static linking

The goal is binaries that ship with **no D runtime dependency** — only the system C library stays
dynamic, and any glibc-based image (which the [injected runtime](../concepts/agent-runtime.md) already
requires) provides it. The default `dub` + LDC build links the D runtime (druntime + Phobos)
*shared*, so the static link is requested explicitly. Built on an *old* glibc base (e.g.
`debian:bullseye`, glibc 2.31) with

```sh
DFLAGS="-link-defaultlib-shared=false -L-lz --linker=lld" dub build :initializer --compiler=ldc2
```

the binary runs unchanged on every glibc-based Kubernetes distro (Debian, Ubuntu, the RHEL family,
Amazon Linux) because it only needs a baseline glibc (and `libz`/`libgcc_s`, present everywhere).
The link needs the `lld` package: ld.bfd older than binutils 2.36 (bullseye's and Rocky 9's 2.35)
can split `.tbss` into two sections at the same address, so two thread-locals share storage. Verify
the D runtime is statically linked in and the binary has a single `.tbss`:

```sh
ldd packages/controller/ai-agent-controller
# libm.so.6, libgcc_s.so.1, libc.so.6, ld-linux, and no libphobos / libdruntime
scripts/check-tbss.sh packages/initializer/ai-agent-init
```

**Alpine** is musl, not glibc, so a glibc binary can't run there; it is built natively on Alpine
instead. A fully-static musl binary is *not* used: LDC's musl static link drags in `libunwind` →
`liblzma` and is brittle, so the portable-glibc + native-Alpine split is the CI strategy (see
[Cross-distro init-container tests](#cross-distro-init-container-tests)).

## Tests

The pure logic in `agentcore` (prompt rendering, the reconcile state machine, the CRD model and its
attribute metadata) is unit-tested with D's built-in `unittest` blocks, asserting via
[fluent-asserts](https://code.dlang.org/packages/fluent-asserts) (`value.should.equal(…)`). It is
scoped to a `unittest` dub configuration, so the shipped binaries link none of it:

```sh
make test          # every package that has tests
dub test :agentcore  # just the library
```

The supervisor's end-to-end behaviour (streaming, file/http sinks, signal forwarding, exit-code
passthrough, and robustness against an agent that leaves a child holding stdout) is covered by an
integration suite that runs the real binary against a configurable **mock agent** (`ai-agent-mock`):

```sh
./scripts/itest-supervisor.sh
```

The **initializer**'s host suite runs the real `ai-agent-init` against a local repo, covering the
clone, idempotent re-runs, lifecycle notifications, and private-repo token auth (asserting the token
never leaks to a sink):

```sh
./scripts/itest-initializer.sh
```

The **pull request delivery** suite drives the init, supervisor and courier through one delivering
run against a local bare origin and a fake GitHub API (the mock agent's `serve` mode). It asserts the
clone keeps no push auth, the branch is pushed and the pull request opened, and a failed agent
delivers nothing:

```sh
./scripts/itest-delivery.sh
```

### Cross-distro init-container tests

The init container self-bootstraps its prerequisites through the distro package manager, so it is
also exercised inside real **minimal images where `git` is absent**, proving it installs git via the
detected package manager and clones for real:

```sh
./scripts/ctest-initializer.sh                                                  # Debian/apt (default)
BUILDER_IMAGE=fedora:40 RUNTIME_IMAGE=fedora:40 ./scripts/ctest-initializer.sh  # dnf
```

Two opt-in checks install a real agent CLI and need network:

| Setting | Script | What it adds |
| --- | --- | --- |
| `CTEST_CLAUDE=1` | `scripts/ctest-initializer.sh` | Runs the real Claude installer and checks `claude` lands in `~/.local/bin`; skipped when `downloads.claude.ai` is unreachable. |
| `CTEST_CODEX=1` | `scripts/ctest-init-portable.sh` | Installs the default Codex CLI (`codexCliVersion`) on each target, then a version chosen through `AGENT_CLI_VERSION` (`CTEST_CODEX_CHOSEN_VERSION`, 0.142.5 by default), and checks `codex --version` reports each. |

```sh
CTEST_CODEX=1 TARGETS="ubuntu:24.04" ./scripts/ctest-init-portable.sh
```

CI runs this in the **Init container** workflow (`.github/workflows/init-container.yml`) across the
top Kubernetes base distros: Debian, Ubuntu, Rocky, and Amazon Linux (one shared glibc build) plus
Alpine (built natively on musl).

### Cross-distro supervisor tests

The supervisor runs inside the Station's (glibc) image, so its integration suite is also run inside
each glibc base distro. Because the supervisor links vibe-d (and so `libssl.so.3`), the stack is
built once on **Rocky 9**: the oldest glibc (2.34) and openssl 3 common to every glibc distro, and
fanned out, carrying the ldc runtime libs and installing `libssl3` where a base image lacks it.
Alpine is **not** a target: the supervisor requires glibc.

```sh
./scripts/ctest-supervisor.sh                          # all four glibc distros
TARGETS="debian:bookworm-slim" ./scripts/ctest-supervisor.sh   # a subset
```

CI runs this on Rocky, Amazon Linux, Debian, and Ubuntu in the **Supervisor container** workflow
(`.github/workflows/supervisor-container.yml`).

### Controller integration test

The controller is exercised end to end on a real cluster, hermetically (no API key, no network in
the run pod), with the agent CLI swapped for a deterministic mock. It drives Agents through two
scenarios: (A) controller wiring — Job creation with an owner reference, status moving
`Pending → Running → Succeeded`, `status.output`/`exitCode` enrichment, and owner-reference garbage
collection; and (B) the **credential path** — an `agent-secrets` Secret injected as
`ANTHROPIC_API_KEY` via `secretKeyRef` reaches the agent child (kubelet → pod → supervisor → child),
proven with a fake key the mock asserts before it succeeds:

```sh
./scripts/itest-controller.sh                       # kind (default)
CLUSTER_TOOL=minikube CLUSTER=minikube ./scripts/itest-controller.sh   # minikube
```

CI runs this on kind in the **Controller container** workflow (`.github/workflows/controller.yml`).
On some very new host kernels kind's containerd balloons the init container's memory and OOM-kills it
before the run starts (it does not reproduce under plain Docker or in CI); on such hosts run it with
`CLUSTER_TOOL=minikube` (the docker runtime), which is unaffected. The real-CLI half of the
credential path (an actual Claude authentication) is a manual repro documented under
[Launch an agent](../tasks/launch-an-agent.md#verify-api-key-auth-end-to-end), kept out of CI so no job
spends real API credits.
