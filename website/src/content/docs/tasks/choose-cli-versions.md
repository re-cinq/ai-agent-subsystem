---
title: Choose CLI versions
description: Change or roll back the Claude, Codex, Gemini, OpenCode or Pi CLI version runs install, without a new subsystem release.
---

Each run installs the agent CLI its `model` routes to. The versions come from the
`agent-subsystem-versions` ConfigMap in `ai-agents`, so one install runs one version of each CLI.
Every release ships the versions it was tested with. Change one to pick up a vendor's fix early, or
to go back when a release misbehaves.

The init container reads its version when the run's pod starts. A change applies to the next run:
runs already started keep their CLI, and the controller needs no restart. AgentDefinitions, Stations
and Agents do not change.

## Set the versions

With Helm, set only the CLIs you want to change:

```yaml
# my-values.yaml
cli:
  claude: "2.1.311"
  codex: "0.142.5"
  opencode: "1.0.180"
```

```sh
helm upgrade ai-agent-subsystem oci://ghcr.io/re-cinq/charts/ai-agent-subsystem --version 0.24.1 \
  --namespace default --values my-values.yaml
```

With kustomize, patch the ConfigMap. `../deploy` is this repository's `deploy/` folder:

```yaml
# kustomization.yaml
resources:
  - ../deploy
patches:
  - patch: |
      apiVersion: v1
      kind: ConfigMap
      metadata:
        name: agent-subsystem-versions
        namespace: ai-agents
      data:
        claude-cli: "2.1.311"
        codex-cli: "0.142.5"
        opencode-cli: "1.0.180"
```

To try a version quickly, patch the cluster. The next `helm upgrade`, `kubectl apply` or GitOps sync
puts the configured version back:

```sh
kubectl patch configmap agent-subsystem-versions -n ai-agents --type merge \
  -p '{"data":{"codex-cli":"0.142.5"}}'
```

## Accepted values

| Helm value | ConfigMap key | Accepts |
| --- | --- | --- |
| `cli.claude` | `claude-cli` | An exact version, such as `2.1.311` |
| `cli.codex` | `codex-cli` | An exact version, such as `0.142.5` |
| `cli.gemini` | `gemini-cli` | An exact version, such as `0.62.0` |
| `cli.opencode` | `opencode-cli` | An exact 1.x version, such as `1.0.180`, or `latest` (the default) |
| `cli.pi` | `pi-cli` | An exact version, such as `1.10.0` |

A pre-release suffix such as `0.168.0-alpha.1` is accepted. Ranges and a leading `v` are not. Helm
rejects a malformed value at install time. One patched straight into the ConfigMap fails the run in
the init container, with the [lifecycle](../../reference/notification-api/#lifecycle-events) reason
`cli-version` and a log line that names the key.

A key that is missing or empty falls back to the version compiled into the agent image's init.

## Before you move off the defaults

Only the default versions are tested with the subsystem.

- **Claude**: the agent image contains the default version, which the init copies without a network
  fetch. Any other version is downloaded by every run, about 360 MB each time.
- **Codex**: 0.142 stopped reading `OPENAI_API_KEY` in `codex exec`. The controller passes the key as
  `CODEX_API_KEY` too, but try a version from before that change on one run first.
- **Gemini**: 0.63.0 and later deny some shell commands in headless runs, even under
  `permission_mode: bypass`. Versions up to 0.68.0 were checked and still do, which is why the
  default stays at 0.62.0.
- **OpenCode**: `latest` can change between two runs. Set an exact version to stop that.
- **Pi**: its release archives link against glibc, so any version runs only on a glibc agent image,
  not on Alpine.

## How downloads are verified

| CLI | Checked against |
| --- | --- |
| Claude | Default version: the SHA-256 compiled into the init. Others: the SHA-256 in the release's `manifest.json` |
| Codex | Default version: the SHA-256 compiled into the init. Others: the release's `codex-package_SHA256SUMS` |
| Gemini | The SHA-512 the npm registry publishes for the version |
| OpenCode | Not verified by the subsystem; OpenCode's own installer downloads it |
| Pi | Default version: the SHA-256 compiled into the init, per architecture. Others: the release's `SHA256SUMS` |

A missing or different checksum fails the init, and nothing is installed. A published checksum comes
from the same vendor as the download: it catches a damaged file, not a compromised vendor.

## Check what a run used

```sh
kubectl get configmap agent-subsystem-versions -n ai-agents -o jsonpath='{.data}'
```

That shows what the next run will install. Claude runs also report what they did install, in the
`version` and `origin` of their `installed`
[lifecycle event](../../reference/notification-api/#lifecycle-events).

To go back to the defaults, remove the `cli` values or the patch and apply again. With Helm, do not
pass `--reuse-values`, which keeps the old ones.
