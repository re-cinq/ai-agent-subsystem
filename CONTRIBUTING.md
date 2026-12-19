# Contributing

This is a [dub](https://dub.pm) monorepo: every D package lives under `packages/`, the docs site
under `website/`. This file is the map; the
[building guide](https://re-cinq.github.io/ai-agent-subsystem/contribute/building/) on the docs
site is the terrain — static-linking rationale, per-script details, and the cluster setup live
there.

## Toolchain

| Tool | Version | Needed for |
| --- | --- | --- |
| D compiler | DMD 2.111 (dev loop, CI) or LDC 1.40 (what ships; frontend 2.110) | everything under `packages/` |
| dub | 1.40+ (bundled with the compiler) | builds and tests |
| lld | any | LDC release and static builds only (`--linker=lld`); the DMD dev loop does not need it |
| GNU make | any | the targets below |
| Node.js | 22 (`.nvmrc` in `website/` and `packages/agent-contracts/`) | contracts package, docs site |
| Go | the version in `packages/agent-contracts-go/go.mod` | `make contracts-go` only |
| JDK + Maven | JDK 17+ (CI uses Temurin 21), Maven 3.9 | `make contracts-java` only |
| Python | 3.10+ | `make contracts-python` only |
| Rust | stable, with rustfmt and clippy | `make contracts-rust` only |
| .NET SDK | 10 | `make contracts-dotnet` only |
| Docker + Buildx | recent | container tests, images |
| kubectl + kind or minikube | recent | controller integration tests (kubectl alone: `make drift`) |
| Helm | 3.19 (pinned in CI) | `make drift` (the Helm chart check) |
| python3 + PyYAML | 3.x | `make drift` (the Helm chart check), `scripts/pin-image-digests.sh` |

`dub.json` declares `toolchainRequirements` (frontend >= 2.094 — the oldest CI-proven compiler,
debian:bullseye's LDC 1.24), so an unsupported compiler fails fast with a clear message instead of
a page of template errors.

LDC builds that ship (the image Dockerfiles, the portable glibc `ai-agent-init` build) link with lld
(`--linker=lld`, so the builder needs the `lld` package). ld.bfd older than binutils 2.36, such as
Rocky 9's and debian:bullseye's 2.35, can split `.tbss` so that two thread-locals share storage;
`scripts/check-tbss.sh <binary>...` fails the build when that happens.

## Everyday commands

`make` (or `make help`) lists every target. The ones you will actually use:

```sh
make test    # unit tests for all six packages that have them
make build   # all runtime + codegen binaries
make itest   # host-level integration tests - no cluster, no docker, runs in seconds
make drift   # fail if generated CRDs / contract types / the Helm chart drifted from their sources
make regen   # regenerate deploy/crds (+ the chart's copy) and every contract package's types
make hooks   # install the pre-push hook that runs the drift checks
```

> Bare `dub test` at the repo root is a silent no-op (the root package is `targetType: none` and
> exits 0 without running anything). Always go through `make test` or name a package:
> `dub test :agentcore`.

A green `make test build drift itest` locally reproduces the main CI job — CI runs these same
targets with the same pinned compiler.

## Generated code

`deploy/crds/` and the types of every contract package (TypeScript, Go, Java, Python, Rust, C#; the
table in `AGENTS.md` lists the files) are all generated from the annotated structs in `packages/agentcore/source/agentcore/crds/`. If you touch those structs, run
`make regen` and commit the output; `make drift` (and CI) fails otherwise. `make hooks` installs a
pre-push hook so you find out before CI does. Skip it once with `git push --no-verify`.

The Helm chart in `deploy/helm/ai-agent-subsystem/` packages `deploy/`; it is not a second source
([ADR-004](adrs/ADR-004-helm-chart.md)). `make regen` writes its `crds/` copy; its `templates/` are
mirrored by hand. `scripts/check-helm-drift.sh` (part of `make drift`) renders the chart with the
default values, with each of `batch.enabled`, `modelCatalog.enabled` and `realtime.enabled`, and with
all three, and diffs each render against `kubectl kustomize` of `deploy/` plus the matching
`deploy/components/*`. After changing `deploy/`, make the chart render the same objects.

Editing the structs usually also affects the contract packages' tests. Each has a target:
`make contracts` (TypeScript), `make contracts-go`, `make contracts-java`, `make contracts-python`,
`make contracts-rust` and `make contracts-dotnet`. All but Go and Rust enforce 100% coverage on the
hand-written client, and all but TypeScript decode each `examples/` manifest and fail on a field
their types miss — the same gates CI applies. You only need the toolchains of the packages your change touches;
CI runs all of them.

## Integration-test tiers

| Tier | Command | Needs |
| --- | --- | --- |
| Host | `make itest` | nothing beyond the D toolchain |
| Cross-distro containers | `make ctest` (or the individual `scripts/ctest-*.sh`) | docker |
| Controller on a cluster | `make itest-controller` | kind or minikube, kubectl, docker |
| Examples on a cluster | `make itest-examples` (`make demo` for one, real when `ANTHROPIC_API_KEY` is set) | kind or minikube, kubectl, docker |
| Live batch event parity | `make itest-batch` (`VENDOR=gemini` for Gemini, `VENDOR=openai` for OpenAI/codex) | `ANTHROPIC_API_KEY` (or `GEMINI_API_KEY`, `OPENAI_API_KEY`), curl (spends two small calls); Gemini also needs node |

The ctest scripts take env overrides (`TARGETS`, `BUILDER_IMAGE`, `CONTAINER_ENGINE=podman`, ...);
each script's header documents its knobs. CI's container workflows call these same scripts, so a
local pass means CI parity.

### Raising a default CLI version

The defaults are D constants: `claudeCliVersion`, `codexCliVersion`, `geminiCliVersion` and `piCliVersion` in
`packages/agentcore/source/agentcore/vendors/<vendor>/setup.d`. To raise one, change together:

- the constant and, for Claude, Codex and Pi, the SHA-256 of each architecture next to it;
- for Claude, the same version and hashes in `scripts/container/Dockerfile.agent`;
- `cli.<vendor>` in `deploy/chart/values.yaml` and `<vendor>-cli` in `deploy/versions.yaml`.

Unit tests fail when these versions disagree. Merging the change also moves re:cinq's own cluster, whose
Claude runs then download the new CLI until a release bakes it into the agent image. An operator can
[choose another version](website/src/content/docs/tasks/choose-cli-versions.md) without any of this.
The fixture recorders below always run the defaults.

### Recorded batch fixtures

The batch translator tests in `packages/agentcore` compare a batch run's events with a recorded
CLI run of the same vendor:

- Claude: `testdata/events/claude-cli.jsonl` (from `scripts/record-cli-events.sh`, which runs the
  CLI version pinned in `scripts/container/Dockerfile.agent` with the run pod's flags) and
  `testdata/batch/anthropic-batch-ended.json` plus `anthropic-result-succeeded.json` (from
  `scripts/record-batch-response.sh`, which submits a one-request batch, polls it every 30s until it
  ends, and deletes it). Both need `ANTHROPIC_API_KEY` and fail fast without it.
- Gemini: `testdata/events/gemini-cli.jsonl` (from `scripts/record-cli-events.sh "" gemini`, which
  runs the gemini-cli version pinned as `geminiCliVersion` in `vendors/gemini/setup.d`, or
  `GEMINI_CLI`, with the run pod's flags) and `testdata/batch/gemini-batch-succeeded.json` (from
  `scripts/record-batch-response.sh "" gemini`). Both need `GEMINI_API_KEY`.
  `testdata/events/gemini-cli-error.jsonl` is a real gemini-cli 0.62.0 run with an invalid key.
- Codex/OpenAI: `testdata/events/codex-cli.jsonl` (from `scripts/record-cli-events.sh "" codex`,
  which runs the codex CLI version pinned as `codexCliVersion` in `vendors/codex/setup.d`, the
  checksum-verified GitHub release package, or `CODEX_CLI`, with the run pod's flags) and `testdata/batch/openai-batch-completed.json` plus
  `openai-output-succeeded.json` (from `scripts/record-batch-response.sh "" openai`). Both need
  `OPENAI_API_KEY`; the CLI recorder hands it to codex as `CODEX_API_KEY`, the variable
  `codex exec` reads. `testdata/events/codex-cli-error.jsonl` is a real codex-cli 0.142.5 run with
  an invalid key.
- Pi: `testdata/events/pi-cli.jsonl` and `pi-cli-error.jsonl` (from `make record-fixtures-pi`,
  which runs `scripts/record-cli-events.sh "" pi` with the Pi version pinned as `piCliVersion` in
  `vendors/pi/setup.d`, or `PI_CLI`, with the run pod's flags). The success run needs
  `ANTHROPIC_API_KEY`, or `PI_MODEL` plus `PI_AUTH_JSON` for a subscription sign-in; the error run
  uses the invalid key `invalid` and `RECORD_ERROR=1`. These are not batch fixtures: they pin the
  terminal, session and usage readers. Pi has no batch API.

**Pending re-record:** `gemini-cli.jsonl` and every `testdata/batch/gemini-*.json` fixture were
written by hand from gemini-cli 0.62.0's stream-json source and Google's Batch API reference,
because no `GEMINI_API_KEY` was available when Gemini batch support landed. Run
`make record-fixtures-gemini` (or `VENDOR=gemini KEEP_FIXTURES=1 make itest-batch`) with a key,
review the diff, commit it, and drop this note. `gemini-batch-pending.json`,
`gemini-batch-failed.json` and `gemini-batch-request-errored.json` have no recorder; reconcile them
with the recorded shapes by hand.

**Pending re-record:** `codex-cli.jsonl` and every `testdata/batch/openai-*.json` fixture were
written by hand from codex's `exec --json` event types (`codex-rs/exec/src/exec_events.rs`) and
OpenAI's Batch and Responses API docs, because no `OPENAI_API_KEY` was available when OpenAI batch
support landed. Run `make record-fixtures-openai` (or `VENDOR=openai KEEP_FIXTURES=1 make itest-batch`)
with a key, review the diff, commit it, and drop this note. `openai-request.json`,
`openai-batch-in-progress.json`, `openai-batch-failed.json` and `openai-output-errored.json` have no
recorder; reconcile them with the recorded shapes by hand.

- `make record-fixtures` re-records the Claude files in place, `make record-fixtures-gemini` the
  Gemini ones, `make record-fixtures-openai` the codex and OpenAI ones, `make record-fixtures-pi`
  the Pi ones. Review the diff and commit it, for example after raising a CLI pin.
- `make itest-batch` records into a temp dir, puts the recordings over the fixtures, runs
  `dub test :agentcore`, then restores the committed fixtures. `VENDOR=gemini` does the same for
  Gemini, `VENDOR=openai` for codex and OpenAI. Set `KEEP_FIXTURES=1` to keep the recordings instead. Run it on release and whenever a CLI
  pin changes, to catch upstream event format changes. Unit tests never read live files: they only
  see what is in `testdata/`.

## Pull requests

- Conventional-commit style titles (`fix(output): ...`, `docs(changelog): ...`), squash-merged.
- Add a CHANGELOG.md entry under `Unreleased` for anything user-visible.
- CI must be green before merge.
