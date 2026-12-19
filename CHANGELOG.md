# Changelog

All notable changes to this project are documented here. Image releases also carry
auto-generated GitHub release notes; this file records the human-facing summary and
the npm package versions.

## Unreleased

## v0.25.0

### Added

- **Runs on the Pi coding agent.** A definition whose `model` is `pi` or `pi/<provider>/<model>` (for example `pi/anthropic/claude-sonnet-4-6`) runs [Pi](https://pi.dev) 1.10.0, installed from its checksum-verified GitHub release. Pi runs resume and pin conversations, follow the recipe's tool lists, read MCP servers (http and stdio, not sse), report their session id, and follow the Microsoft Foundry switch for `pi/anthropic/...` and `pi/openai/...` models, with `pi/azure/<deployment>` reaching Azure OpenAI directly. A Pi definition must map its provider's key in `resources.secrets`; one that does not fails before any Job starts. Set the version with `cli.pi` or the `pi-cli` key. See [AgentDefinition: Pi models](https://re-cinq.github.io/ai-agent-subsystem/reference/crd-agentdefinition/#pi-models).
- **The controller survives a node drain.** The install now has a `PodDisruptionBudget` for the controller (`minAvailable: 1`), so a drain or cluster upgrade evicts one replica at a time, and a topology spread constraint that prefers a node for each replica.

### Changed

- **A failed init step says what it printed.** When a tool step of the init container exits non-zero (a `git clone` exiting 128, a checkout, an install), its `init`/`failed` event now carries the step's last five stderr lines, joined with ` | ` and cut to 500 characters, as its `reason`, with any credentials in a url redacted. Before, the event held only the tool and the exit code, and the error itself stayed in the init container's log, which is gone with the pod. The lines still reach the pod log as before.
- **An agent that exits 0 after reporting a failure fails the run.** When the CLI's last event says the run failed but the process exits 0, the run now ends `Failed` with exit code 1 instead of `Succeeded`, and starts its `modelFallback`. Pi exits 0 on a failed model call; other CLIs that already exit non-zero are unaffected.
- **`max_turns` applies to Gemini and OpenCode, and Codex and Pi refuse it.** Until now only Claude runs stopped at the cap. A Gemini run now fails when it passes it, and an OpenCode run uses its last turn to answer without tools. Codex and Pi have no turn limit, so an Agent whose definition sets `max_turns` for one of them, as `model` or `modelFallback`, fails before any Job starts. Before upgrading, remove `max_turns` from such definitions. See [Turn limits](https://re-cinq.github.io/ai-agent-subsystem/reference/crd-agentdefinition/#turn-limits).
- **`@re-cinq/agent-contracts` declares Node.js 22 or newer** in `engines`. npm warns on an older Node; the code is unchanged.

### Fixed

- **An idle watch of Agents stays open.** The controller's watch ran on a connection with the 30 s read timeout of ordinary requests, so it broke about once a minute (`inform: Peeking TLS stream: ...`) and runs were picked up by the 15 s poll for about half of the time. The watch now has its own connection, and lasts until the API server closes it after 5 minutes.
- **`git diff` works in Gemini runs.** gemini-cli starts every shell command with empty git settings, `diff.external` among them, and git then fails with `external diff died`. The init now puts a `git` wrapper on a Gemini run's PATH that drops the empty ones. A clone's own credential helper, SSH command and git hooks apply to the agent's git commands again, as they do on the other CLIs.

## v0.24.1

### Fixed

- **A watch that breaks no longer starts runs again.** When the controller's watch of Agents ended with an error (a dropped connection, a TLS error), the next watch resumed from the last full list and handled every event since a second time, so each Agent deleted in between got a Job again, whose pods failed to start because the Secret key of their finished run was gone. The watch now resumes after the last event it handled.

## v0.24.0

### Added

- **Each install chooses its agent CLI versions.** The `cli.*` chart values, or the `*-cli` keys of the `agent-subsystem-versions` ConfigMap, now decide which Claude, Codex, Gemini or OpenCode CLI the next run installs, with no subsystem release or controller restart. The defaults are unchanged. A Claude or Codex version other than the default is checked against the SHA-256 its vendor publishes. See [Choose CLI versions](https://re-cinq.github.io/ai-agent-subsystem/tasks/choose-cli-versions/).

### Changed

- **`cli.*` chart values take effect.** Until now they only changed the published ConfigMap. Before upgrading, check any you override or keep through `helm upgrade --reuse-values`: runs will install those versions.
- **The Gemini CLI download is verified.** The init checks the npm tarball against the SHA-512 the registry publishes and fails the run when they differ.

## v0.23.0

### Added

- **A `secrets` entry can name the Secret it reads.** An entry of an AgentDefinition's `resources.secrets` or of an Agent's `secrets` takes an optional `secret`, the name of a Secret in the run's namespace: `agent-secrets` when left out, or a name that starts with `agent-secrets-`, such as one Secret per repository. The kubelet resolves the key at pod start, so the controller still reads no Secret. An entry that names any other Secret fails the Agent with the entry's name, and an MCP server's `env` entry that sets `secret` is refused. The ModelCatalog and batch execution read `agent-secrets` alone and skip a vendor key that sits in another Secret. `SecretRef` gains `secret` in every contract package.

## v0.22.0

### Added

- **`/metrics` counts each run's model cost at list price.** `agent_cost_usd_total{model}` adds the `costUSD` each model reports in a finished run's final usage report, batch runs included. Only Claude reports a cost; Gemini and Codex runs add nothing rather than zero. `agent_tokens_total` now also counts only the final report, which already sums the whole session. (#398)

- **`/metrics` counts the compute each run's pod requested.** `agent_pod_cpu_seconds_total{model}` and `agent_pod_memory_byte_seconds_total{model}` add the `agent` container's CPU and memory requests times the run's duration when its pod ends, so a recording rule can price a run's compute. A Station template that sets no `resources` counts the defaults the controller gives it. (#401)

- **`/metrics` tells an infrastructure failure from a story failure.** `controller_run_failures_total` gains a `reason` label next to its `kind`: `infrastructure` when a precondition failed (image pull, OOM kill, eviction, a missing Secret or reference, a failed init container, a preemption), `timeout` when a Job, supervisor or batch deadline passed, and `agent` otherwise. Queries on `kind` keep working. (#400)

- **`/metrics` counts the runs killed before they reported usage.** `agent_runs_killed_without_usage_total{reason}` counts a failed run whose output holds no usage report, by why its pod ended: `oom`, `evicted` or `timeout`, plus `cancelled` for a run preempted under the Replace policy. Their model cost shows nowhere else. (#399)

- **`/metrics` counts the tokens each run used.** `agent_tokens_total{model,reasoning,direction}` adds up the final usage report of every finished run, per model and direction (`in`, `out`, `cache_read`, `cache_write`), for Claude and Gemini runs, batch runs included. Codex reports name no model and are not counted yet. (#397)

### Changed

- **A failed Agent says when its pod ran out of memory or was evicted.** `status.failureReason` now leads with what the pod itself reports: `OOMKilled (memory limit 2Gi); BackoffLimitExceeded` when the `agent` container was OOM-killed, or `Evicted: <the pod's message>; BackoffLimitExceeded` when the node evicted the pod. A Job past its deadline, and a pod already garbage-collected, keep today's text, and neither starts a fallback model. (#435)

## v0.21.9

### Fixed

- **A Gemini run whose model API refuses the call now restarts on its fallback model.** gemini-cli exits with the HTTP status of the refused call, which a process exit cuts to one byte: `400` ends as 144, `429` as 173, `503` as 247. The controller takes every code from 128 up for a signal, so `modelFallback` never started for a rate limit, spent quota or an outage at Google. The supervisor, which can tell a signal from an exit, now reports an exit above 127 that no signal explains as `1`, in the container's exit code and in the `agent`/`failed` event. Codes 129 to 143 (a shell's word for a signal) and a killed process are reported as before.

## v0.21.8

### Added

- **A skill download can carry a credential.** `resources.skills_source_authorization_secret` is a new optional field of a recipe, naming an `agent-secrets` key. The init sends that key's value as the `Authorization` header of each `<skills_source>/<name>.tar.gz` download, so a registry can tell callers apart and serve each its own version of a skill. The value reaches the init container only, as `AGENT_SKILLS_AUTHORIZATION`, goes to `curl` on stdin and never appears in an argv; the agent container does not get it, and a recipe cannot set that variable itself. The settings and hook bundle fetches are unchanged. Unset, nothing changes.

## v0.21.7

### Added

- **A run can restart on a fallback model when its agent CLI fails.** `modelFallback` is a new optional field next to `model`, on `AgentDefinition.spec` and, for one run, on `Agent.spec`. When the `agent` container exits with a code from 1 to 127 other than 124, the controller starts a second Job, `agent-job-<agent>-fallback`, on that model, which may be another vendor's, and sets `status.modelFallback: true`; `jobName`, `exitCode`, `output` and `failureReason` then describe the second run. A deadline, an evicted or cancelled pod, a failed init container and a failed pull request delivery do not start it, and it happens once. `modelFallback` is refused with `execution: realtime` and when the fallback model's vendor cannot run the recipe's `mcp_servers`. See [Fallback model](https://re-cinq.github.io/ai-agent-subsystem/concepts/agent-runtime/#fallback-model). (#417)

## v0.21.6

### Added

- **Gemini runs can call Vertex AI as the run pod's own Google identity.** When `agent-secrets` holds `GOOGLE_GENAI_USE_VERTEXAI`, `GOOGLE_CLOUD_PROJECT` and `GOOGLE_CLOUD_LOCATION`, gemini runs get them as optional env vars and gemini-cli calls Vertex AI instead of the Gemini API, with no API key; `GEMINI_API_KEY` becomes optional in the pod. A definition's own value for one of them wins. The chart's new `runPods.gkeMetadataServer` (off by default) lets run pods reach GKE's metadata server for their Workload Identity token; turn it on only on GKE with Workload Identity, where that server never hands out the node's credentials. Unset, nothing changes.
- **Codex and the ModelCatalog probe pass an API gateway that takes the Foundry key only in a header of its own.** Such a gateway, for example Azure API Management, refuses `Authorization: Bearer` and `api-key`, so Codex runs and the catalog's probes were answered `401`. Two optional `agent-secrets` entries name the header: `AZURE_OPENAI_API_KEY_HEADER` (Codex writes `env_http_headers` in place of `env_key` in its provider block, and the probe sends the key in that header) and `ANTHROPIC_FOUNDRY_API_KEY_HEADER` (the probe only; Claude Code sends `x-api-key` on Foundry by itself). Unset, nothing changes. See [Behind an API gateway](https://re-cinq.github.io/ai-agent-subsystem/tasks/run-on-foundry/#behind-an-api-gateway).

### Fixed

- **Runs share nodes again on GKE Autopilot.** Run pods carried `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"` (#168) so a scale-down could not kill a live run. On Autopilot that annotation also makes the pod an extended-duration pod, which gets a node of its own: every run started a node and drained it, about 385 nodes a day on re:cinq's cluster, and their system pods' metrics drove that cluster's Prometheus out of memory. The controller now creates a PodDisruptionBudget for each run instead (`minAvailable: 1`, selecting that run's pod, named and owned like its Job), which keeps scale-downs and node upgrades off a live run without asking for a dedicated node. The controller's Role gains `create` on `policy/poddisruptionbudgets`; a cluster installed from `deploy/rbac` or the chart picks it up on upgrade.

## v0.21.5

### Fixed

- **A run no longer fails because its agent CLI cannot continue the conversation it was handed.** A run with `resources.conversation.id` restores an archive and asks the CLI to resume it. Nothing records which vendor's CLI wrote the archive, so after an AgentDefinition's model moved from Gemini to Claude, `claude --resume <id>` found no session, printed `No conversation found with session ID` and exited `1` before its first turn, on every run that continued that conversation. An unreadable transcript or a missing archive ended the same way. The supervisor now holds back the output of a resuming agent until its CLI announces a session; when the agent exits non-zero without one, it logs what the agent printed under `[conversation]`, raises one `agent`/`running` lifecycle event with `tool: "conversation"` and `reason: "resume-failed"`, and runs the agent again without the resume, within the run deadline. The agent then works from its prompt alone: the earlier turns are lost, and the conversation saved under `pin` starts at this run. A realtime session is unchanged. See [Continuing a conversation](https://re-cinq.github.io/ai-agent-subsystem/concepts/agent-runtime/#continuing-a-conversation).

## v0.21.4

### Added

- On a cluster whose `agent-secrets` holds `AGENT_PROVIDER=foundry`, the ModelCatalog probes each model the AgentDefinitions name on its Foundry deployment and adds one `provider: foundry` entry per vendor. A `404` leaves the model out; a `401`, `403` or `5xx` is the entry's `error`. The ModelCatalog reference says when a caller should treat a model as not verified.

### Fixed

- **A sink that is behind at exit still receives the terminal event.** At exit the supervisor waited 5 seconds for the events still queued for its HTTP sinks and then left, so a sink more than 5 seconds behind never received `agent` / `succeeded` or `failed`, and a consumer that settles its work on that event kept waiting. The wait is now 60 seconds, and `AGENT_SINK_FLUSH_MS` on the run container sets it (unset, non-numeric or not positive means the default). An unreachable sink therefore holds the pod for up to that long after the agent exits, instead of 5 seconds. A run stopped at its deadline still waits at most 5 seconds. See [Delivery & retry](https://re-cinq.github.io/ai-agent-subsystem/reference/notification-api/#delivery--retry).

## v0.21.3

### Fixed

- Claude Code now starts for recipes without a skills registry. The initializer creates empty settings when needed and preserves existing settings on retry. Agent pods install Claude Code 2.1.329.

## v0.21.2

### Changed

- Agent pods install Claude Code 2.1.328 on Linux amd64 and arm64. To run Sonnet 5.5, set `spec.model` to `claude-sonnet-5-5` on the Agent or AgentDefinition.

## v0.21.1

### Fixed

- **`gh` is authenticated on a GitHub Enterprise Server host.** The first repository credential was aliased only to `GH_TOKEN`, which `gh` reads for github.com and ghe.com. A run on a self-hosted GitHub Enterprise Server cloned and pushed, but `gh pr view`, `gh pr diff` and `gh pr comment` ran unauthenticated. The same credential is now also offered as `GH_ENTERPRISE_TOKEN`, from the same `agent-secrets` key, unless the recipe sets `GH_ENTERPRISE_TOKEN` itself, as an env variable or a secret. A run with `delivery.pullRequest` keeps it out of the agent container, as it does `GH_TOKEN`.

## v0.21.0

### Added

- **Claude Code and Codex can run on Microsoft Foundry.** Add `AGENT_PROVIDER: foundry` to the `agent-secrets` Secret, with `ANTHROPIC_FOUNDRY_BASE_URL` and `ANTHROPIC_FOUNDRY_API_KEY` for Claude Code and `AZURE_OPENAI_BASE_URL` and `AZURE_OPENAI_API_KEY` for Codex. AgentDefinitions, the chart and the controller settings do not change. Codex gets a `foundry` provider block in its `config.toml`, and Claude Code runs with `CLAUDE_CODE_USE_FOUNDRY=1`. Any other `AGENT_PROVIDER` value fails the run with reason `provider`. See [Run on Microsoft Foundry](https://re-cinq.github.io/ai-agent-subsystem/tasks/run-on-foundry/).

### Changed

- **The vendor key reference is optional in the pod for Claude Code and Codex runs.** `ANTHROPIC_API_KEY` and `OPENAI_API_KEY` (and Codex's `CODEX_API_KEY` copy) no longer block the pod when the `agent-secrets` entry is missing. Before, the pod stopped with `CreateContainerConfigError`. Now the run starts and the CLI reports the authentication error.

## v0.20.1

### Fixed

- **The git-credential broker is asked for a repository on any https git host, not only github.com.** The repository's `owner/name` was read only from a `https://github.com/` url, so a repository on another host skipped the broker and its clone and push ran without the broker's credential. A recipe that delivers a pull request for a repository on another host must name that host's REST API in `delivery.pullRequest.apiUrl`; without it the Agent is refused before its Job exists, since the default reaches only github.com.

## v0.20.0

### Added

- **Every install says which versions it runs.** A ConfigMap `agent-subsystem-versions` in `ai-agents` holds the release (`version`) and the CLI each vendor's init installs (`claude-cli`, `codex-cli`, `gemini-cli`, `opencode-cli`), a read-only contract for any reader in the cluster; the controller Deployment carries the release as `app.kubernetes.io/version`. The chart reads the CLI versions from the new `cli.*` values, which the release script sets from the D pins, and a unit test fails when they differ.

## v0.19.0

### Added

- **Skills reach Gemini CLI and Codex.** After staging into `$HOME/.claude/skills`, the init copies every skill, the cloned repo's own included, into `$HOME/.agents/skills`, the folder both CLIs read user skills from (Claude Code ignores it). It is a copy, as Codex skips symlinks, and best-effort like the rest of the skills tool.
- **The skill fetch carries the run's model in an `X-Agent-Model` header.** A registry may use it to tailor a skill to the model that will read it. The value is read from `$AGENT_MODEL` at run time, so it never enters the command string, and is empty when the run names no model.

## v0.18.0

### Fixed

- **Pods are no longer killed in init on runtimes with an unlimited open-file limit.** containerd 2.x (kind's node image, for one) gives a container a soft and hard `RLIMIT_NOFILE` of 2147483584, and an LDC build's `std.process` sizes an 8-byte-per-descriptor buffer from that limit in every child it forks, about 16 GB against the init container's 2Gi, so the first spawn ended the pod in `Init:OOMKilled`. The init and the supervisor now lower their own soft limit to 1048576 (Docker's default, what runs had until then) at startup, before spawning anything; a limit already at or below that is untouched. The container tests run the init and the supervisor under the runtime's limit and a 2g cap.

### Changed

- **Run pods install Claude Code CLI 2.1.311 and Codex CLI 0.167.1.** Claude moves from 2.1.267 to the `stable` release 2.1.311 (agent image build args and the init fallback, both checksum-pinned) and Codex from 0.142.5 to 0.167.1 (statically linked musl packages, SHA-256 checked before unpacking). Gemini CLI stays at 0.62.0: as of 0.68.0 a non-interactive run still has an allowed shell call turned into a denial when its flags came from earlier tool output or a build or test command follows a build-file edit, and nothing can override it.
- **The README says how re:cinq deploys the operator.** Argo CD watches `deploy/chart` and `deploy/clusters/internal-cluster.values.yaml` and deploys into `ai-agents` on `internal-cluster`; a release is a merge to main, a rollback a revert, and nothing is applied to that cluster by hand. AGENTS.md points there from its deploy section.

## v0.17.0

### Fixed

- **An image without a baked Claude CLI installs the pinned release, checksum-verified.** The fallback no longer pipes `claude.ai/install.sh` into bash; it downloads the CLI the agent image pins (2.1.267) for the pod's architecture and installs it only when its SHA-256 matches. A unit test keeps the pin equal to the Dockerfile's `CLAUDE_CLI_*` build args (#74).
- **The agent container's root filesystem is read-only.** Agent code can now write only to its HOME bundle, the workspace and a new scratch `/tmp`, each a pod-owned `emptyDir`; a Station volume named `tmp` is replaced like the other reserved ones (#64).
- **Preempting a run can never delete every Agent, and its Job goes with it.** `deleteAgent` refuses an empty name, which would have sent a DELETE to the Agents collection URL, and every delete now asks for background propagation so the preempted run's Job is collected after it (#70).
- **The supervisor no longer loses a shutdown signal or signals a recycled pid.** A SIGTERM that arrives while the agent is still being spawned is held and delivered once it has a pid, and the agent's pid is cleared when it is reaped, so a late force-down cannot hit an unrelated process (#128).
- **Controller API client gaps.** Watches ask for bookmarks, so a quiet namespace no longer falls into a full re-list when its resourceVersion is compacted. A CA bundle that fails to load is logged, and none is configured out of cluster. A status patch for an Agent deleted mid-reconcile is dropped, not logged as an error on every poll. The controller refuses to start without `POD_NAME` or `HOSTNAME`, not falling back to an identity two replicas could share (#118).
- **`maxConcurrentRuns` holds when the poll pass and the watch reconcile at the same time.** The two used to decide admission separately, so while one waited on a Job create, the other could admit a second run against a cache that did not show the first. Reconciles now take turns, and a run the controller starts counts at once, before the watch confirms it (#135).
- **A controller replica stops leading before its Lease can expire.** Leadership now lapses 10s after the last successful renew, measured on the clock instead of counted in failed ticks, so a renew that hangs on a degraded API server no longer leaves two replicas reconciling at once (#106).
- **A dead sink no longer costs the pod log the end of a run's output.** The supervisor writes each event to stdout as it reads it and hands it to the sinks through an in-order queue that a separate task delivers, so a sink's retries no longer slow the stdout reader. At exit it waits up to 5s for the queue to empty (#104).
- **A sink that never answers no longer holds the run open.** The supervisor's sink, upload and conversation requests now give up after 5s without a connection and 10s (events) or 60s (uploads) without a response, so the run still tears down promptly instead of waiting out the Job deadline (#103).
- **OpenCode runs find the CLI they installed.** The installer puts `opencode` in `~/.opencode/bin`, which the run container's `PATH` now includes, so a run without a pre-baked CLI no longer fails with `opencode: command not found` (#105).

## v0.16.1

### Fixed
- **The Python contracts publish to PyPI.** The v0.16.0 publish job pinned a PyPI publish action
  commit that does not exist, so `re-cinq-agent-contracts` was never uploaded. 0.16.1 is its first
  release; the other contract packages are unchanged from 0.16.0.

## v0.16.0

### Added
- **Python, Rust and C# contracts.** Three more client packages generated from the same D model as
  the CRDs, each with the same client as the TypeScript, Go and Java ones (create, get, find and
  wait for runs, read the ModelCatalog, server-side apply AgentDefinitions and Stations):
  - **Python** `re-cinq-agent-contracts` (PyPI): Pydantic v2 models over the official `kubernetes`
    package. Attributes are snake_case and accept the wire names; unknown fields are kept.
  - **Rust** `agent-contracts` (git dependency at the release tag): serde types that implement
    `kube::Resource`, so `kube::Api<Agent>` works directly.
  - **C#** `ReCinq.AgentContracts` (GitHub Packages): types for the official `KubernetesClient`
    package, targeting .NET 8+.

  In every language an unset optional field is left out so the server's default applies, and an
  unknown enum value reads as the first member like the controller does. `make drift` checks the
  new generated files, `make contracts-python`, `contracts-rust` and `contracts-dotnet` run the
  tests, and each `v*` tag publishes the Python and .NET packages. `scripts/bump-contracts-version.sh`
  sets every contract package's version for a release PR. The docs gain a client guide per language.

### Added
- **Java contracts: `com.re-cinq:agent-contracts`.** Typed Java classes for every CRD, generated from
  the same D model as the CRDs and the TS and Go packages (new `ai-agent-tsgen emit-java`). The kinds
  extend fabric8's `CustomResource<Spec, Status>` with `@Group`/`@Version`/`@Plural`/`@ShortNames`
  and get a `*List` type, so they work with any fabric8 `KubernetesClient`, including the one
  Spring Cloud Kubernetes injects; nested types are Jackson beans. An `AgentContractsClient`
  mirrors the Go and TS clients: `createAgent`, `getAgent`, `findAgents`, `waitForAgent`,
  `getModelCatalog`, `applyAgentDefinition`, `applyStation` and `isTerminal`. Numbers are boxed so an
  unset field keeps the server's default, and an unknown enum value decodes to the first member like
  the controller does. `make drift` checks the Java types, `make contracts-java` runs the tests
  (every `examples/` manifest must decode with unknown fields rejected; 100% coverage on the client),
  and each `v*` release deploys the jar to GitHub Packages at the version in `pom.xml`, which
  `scripts/check-contracts-version.sh` now checks alongside `package.json`.
- **Client guides for TypeScript, Go and Java.** A new Clients section in the docs has one page per
  language: install, connecting to the cluster (a `fetch` transport, a controller-runtime scheme, a
  Spring Cloud Kubernetes bean), launching and waiting for a run, applying recipes, the permissions
  each call needs and how to test without a cluster.

## v0.15.0

### Added
- **An Agent carries its run's wiring, so one AgentDefinition serves many runs.** `Agent.spec` gains
  optional `repos`, `conversation`, `output` (`sinks`, `select`, `watch`), `secrets` and `env`, for the
  values that belong to a single run rather than to the recipe. Before it builds the Job, the
  controller lays the Agent's values over its AgentDefinition's: an Agent's
  `repos`, `output.sinks` and `output.select` replace the recipe's, its `conversation` replaces the
  recipe's fields it sets, and its `secrets`, `env` and `output.watch` replace the recipe's entry of
  the same `name` (`event` for a watch) and add the rest. The initializer, supervisor, batch and
  realtime paths all see the merged values. An Agent that sets none of them behaves as before, and
  existing AgentDefinitions that set these fields keep working. The contract types in both packages are
  regenerated, and `examples/shared-recipe.yaml` shows two Agents sharing one AgentDefinition.
- **The Agents still using an AgentDefinition can be listed.** Before it acts on a Pending Agent, the
  controller labels it `agents.re-cinq.com/station` and `agents.re-cinq.com/agent-definition`, then acts
  on the next reconcile; `kubectl get agents -l agents.re-cinq.com/agent-definition=<name>` lists them
  before the recipe is deleted. Run pods carry the `agent-definition` label too.

## v0.14.0

### Added
- **The Helm chart can enable GitHub webhooks.** `webhooks.enabled=true` adds what the
  `deploy/components/webhooks` component does: `WEBHOOKS_ENABLED`/`WEBHOOK_PORT` and the `webhooks`
  container port on the controller, the `agent-controller-webhooks` Service, and the controller's
  `get` on the `agent-secrets` Secret. The Helm drift check covers the new toggle.
- **AgentSpawner: runs from signed GitHub webhooks.** A spawner's new `spec.github` trigger
  (`secretRef`, `events` such as `issues.labeled`, optional `label` and `repository` filters) starts
  a run for each matching delivery to `POST /v1/namespaces/<ns>/agentspawners/<name>/github`, served
  on port 8083 by every controller replica. The receiver checks `X-Hub-Signature-256` against the
  HMAC key the spawner names in `agent-secrets` in constant time (401 when missing or wrong; 404 for
  an unknown spawner; 413 over 1 MiB; 202 with the reason for a signed delivery that does not
  match). The Agent is named `<spawner>-<X-GitHub-Delivery>` and labelled
  `agents.re-cinq.com/github-delivery`, so a redelivery starts no second run. The issue fills the
  `issue_number`, `issue_title`, `issue_body`, `issue_url` and `repo` parameters and `targetRepo`;
  a webhook run never carries the `git_credential` parameters. `schedule` is now optional: a
  spawner needs `schedule`, `github` or both. Opt in with the `deploy/components/webhooks` component
  (Service, `WEBHOOKS_ENABLED`, `get` on `agent-secrets`). Issue text is untrusted prompt input; see
  [Trigger runs from GitHub](https://re-cinq.github.io/ai-agent-subsystem/tasks/trigger-from-github/).
- **Go contracts: `github.com/re-cinq/ai-agent-subsystem/packages/agent-contracts-go`.** Typed Go
  structs for every CRD, generated from the same D model as the CRDs and the TS package (new
  `ai-agent-tsgen emit-go`), with DeepCopy methods, `*List` types and `AddToScheme` for client-go
  and controller-runtime. A small `Client` mirrors the TS one: `CreateAgent`, `GetAgent`,
  `FindAgents`, `WaitForAgent`, `GetModelCatalog`, `ApplyAgentDefinition` and `ApplyStation`.
  Fields the schema defaults are pointers, so an unset field keeps the server's default. `make drift`
  now checks the Go file too, and each `v*` release tags the module as
  `packages/agent-contracts-go/vX.Y.Z`. The CRD type list lives in one place
  (`agentcore.crds.registry`), read by crdgen and both emitters.
- **AgentSpawner: cron-scheduled runs.** A new `AgentSpawner` CRD (`asp`, `v1beta1` only) creates an
  Agent in `spec.stationRef` with `spec.parameters` on a five-field UTC cron `spec.schedule` (`*`,
  numbers, ranges, steps and lists; Sunday is 0 or 7). `concurrencyPolicy: Forbid` skips a tick while
  an Agent it created is still `Pending` or `Running`; `suspend: true` pauses it. The leader checks
  spawners every 15 seconds and records the slot in `status.lastScheduleTime` and `status.lastAgent`,
  so a restart or failover neither repeats nor drops a run, and after an outage a spawner runs once
  for the latest missed slot. Spawned Agents are named `<spawner>-<slot minute>`, labelled
  `agents.re-cinq.com/spawner=<name>` and owned by the spawner; the Station's history limits prune
  them. The controller role gains `create` on `agents` and access to `agentspawners`, and the
  `agent-launcher` role can manage spawners. TS and Go contracts include the new types. See
  [Schedule runs](https://re-cinq.github.io/ai-agent-subsystem/tasks/schedule-runs/) and
  `examples/nightly-story.yaml`.
- **Runs can open a pull request without the agent holding a push token.** An AgentDefinition with
  `delivery.pullRequest` (`base`, `titleTemplate` rendered from the Agent's parameters, `draft`,
  `apiUrl`) delivers a successful run's commits as a GitHub pull request and records its URL in
  `status.prUrl`, which nothing wrote before. The agent container then gets no repo token, no
  `GH_TOKEN` and no `AGENT_GIT_CREDENTIAL`/`AGENT_GIT_CREDENTIAL_URL`, and the init clones without
  persisting a credential helper, token file or auth header into the clone. When the agent exits, the
  supervisor writes a `git bundle` of the clone's `HEAD` to a shared `outbox` volume. A new `courier`
  container (`ai-agent-init courier`, from the agent image) holds the token, pushes the bundle to
  `refs/heads/<branch>` (the Agent's `branch`, default `agent/<name>`), opens the pull request on the
  Agent's `targetRepo` or the repo's own `owner/name` (reusing one already open from that branch), and
  raises a `{"kind":"delivery",…}` event. The controller reads it from the courier container's log
  only. A failed push or API call fails the run with `failureReason: pull request delivery failed: …`.
  Delivery needs `execution: interactive` and a repo with a `token_secret` or a credential broker;
  otherwise the Agent fails before a Job is created. `@re-cinq/agent-contracts` adds `DeliverySpec`
  and `PullRequestDelivery`. New task page: *Open pull requests*.
- **Helm chart, published as a signed OCI artifact.** `helm install ai-agent-subsystem
  oci://ghcr.io/re-cinq/charts/ai-agent-subsystem --version <version> --namespace default` installs
  the same objects as that release's `install.yaml`. The values are `controller.image.repository`,
  `controller.image.digest` and `agentImage` (digest-pinned only; tags are rejected by the values
  schema) and the toggles `batch.enabled`, `modelCatalog.enabled` and `realtime.enabled`, which match
  the `deploy/components/*` kustomize components. Each `v*` release pushes the chart, signs it with
  cosign (keyless, same identity as the images) and attaches the `.tgz` to the GitHub Release.
  Kustomize stays the source of truth (ADR-004): `scripts/check-helm-drift.sh`, now part of
  `make drift`, fails when the chart and `deploy/` render different objects.

### Changed
- **The CRDs are now `agents.re-cinq.com/v1beta1`.** Objects are stored at `v1beta1`, and the
  controller, the generated contracts and every example and doc use it. Nothing needs converting:
  `v1alpha1` is still served with the same schema. The group and version are defined once
  (`agentcore.crds.api_group`), and crdgen, tsgen, the controller's API paths and Job owner
  references all read them from there. `@re-cinq/agent-contracts` now exports `GROUP` and
  `VERSION` from its generated types, and `VERSION` is `"v1beta1"`.

### Deprecated
- **`agents.re-cinq.com/v1alpha1`** is still served, but the API server answers each request for
  it with a deprecation warning. It won't be removed before `v1`. The install guide's *API versions
  and upgrading* section shows how to rewrite existing objects so they are stored at `v1beta1`.

### Fixed
- **A Station template refused for host access now fails its Agent.** A template with
  `hostNetwork`, `hostPID`, `hostIPC`, a `hostPath` volume or a privileged container, or one
  missing its `agent` container (or clashing with the courier name or the realtime prompt port),
  used to leave the Agent `Pending` while the controller retried and logged the error every tick.
  The Agent now goes `Failed` with `status.failureReason` naming the field, and no Job is created.
- **The release pin step no longer breaks the realtime guide's release URLs.** Its `?ref=` rewrite
  matched `v\S+`, which swallowed the closing backtick and comma after the version, so v0.13.0's
  *Realtime sessions* page rendered both component URLs as broken code spans. It now matches only
  the version, and the page is repaired.
- **Two MCP credentials that map to the same pod variable no longer leak one server's secret to
  the other.** Credential names fold to `MCP_<SERVER>_<NAME>` (and a legacy `headers_secret` to its
  key in capitals), so server `a-b` with header `C` and server `a` with header `B-C`, or servers
  `Tools` and `tools`, landed on one variable. The controller injected only the first, and the
  second server silently sent the first one's secret. Such a definition now fails the Agent with
  `resources.mcp_servers "<server>" "<name>" lands on env var <VAR>, which another credential already
  uses; rename the server, header or env`. Credentials that share a variable and the same `ref`
  stay allowed.

## v0.13.0

### Added
- **`make demo`: from a checkout to a finished run in one command.** It builds the images, creates a
  kind (or `CLUSTER_TOOL=minikube`) cluster, installs from `deploy/`, and runs the story-writer
  example, printing the agent's output. With `ANTHROPIC_API_KEY` set the run is real; without it a
  mock agent stands in, so it needs no key. `EXAMPLES=all` runs every example. CI now runs
  `make itest-examples` (every example schema-checked and run, mocked) on changes to `examples/`,
  `deploy/` or `packages/`, so a broken example fails the build. `examples/run-agent.sh` honours
  `KUBE_CONTEXT` to target a context other than the current one.
- **Isolating runs with gVisor or Kata is documented and tested.** A Station's
  `template.spec.runtimeClassName` already reached every run pod; a unit test now pins that, the new
  *Isolate runs* guide covers setting it up (and what the controller enforces regardless), and
  `examples/station-gvisor.yaml` is a ready Station.
- **Realtime sessions: an agent CLI that stays up and takes prompts over HTTP.** An AgentDefinition
  with `execution: realtime` starts its run as usual, with the rendered prompt as the first turn, then
  keeps the session open. Callers send more prompts with
  `POST /v1/namespaces/<ns>/agents/<name>/prompt` (`{"prompt":"…"}`, answered 202 with the turn
  number and session id) and end it with `POST …/close`, through the controller's new prompt API
  (port 8082, Service `agent-controller-api`, bearer token from the `agent-realtime` Secret). The
  controller forwards each request to the run pod's supervisor on port 8090. Claude runs one process
  fed turns on stdin; Codex and Gemini run one process per turn, resuming the session; opencode and
  `exec` start every turn fresh and raise a `no-continuity` warning. Turns run one at a time, at most
  16 queued, and each raises `{"kind":"turn",…}` events. The session ends, saves its conversation
  under its session id and goes `Succeeded` when it is closed, receives no prompt for
  `realtime.idleTimeoutMinutes` (default 15), or is signalled; the Station's `deadlineMinutes` stays the
  hard limit. The save needs `resources.conversation.source` and a vendor that keeps state.
  `status.sessionId` is recorded as soon as a prompt's reply reveals it (for a fresh Codex or Gemini
  session, from the second prompt on, since the first turn announces it), and an Agent with
  `spec.resumeSession: <id>` restores that conversation from `resources.conversation.source` and waits
  for prompts without sending the definition's prompt. Realtime is opt-in through the
  `deploy/components/realtime` kustomize component, which also adds a NetworkPolicy letting only
  controller pods reach port 8090 of realtime run pods.

- **Runs report their agent session id.** The supervisor raises a `{"kind":"session","id":…}` event
  when the agent's stream announces its session (Claude `system`/`init`, Codex `thread.started`,
  Gemini `init`), and again right before the final `agent` lifecycle event. The controller records
  the last one as `status.sessionId` when the run ends. `@re-cinq/agent-contracts` adds
  `AgentStatus.sessionId`.

- **A `ModelCatalog` resource lists the models the subsystem can run.** The controller keeps one
  object, `default` (short name `mc`), in its namespace. It collects the `agent-secrets` keys that
  AgentDefinitions map as `ANTHROPIC_API_KEY`, `OPENAI_API_KEY` or `GEMINI_API_KEY`, calls each
  vendor's list-models API with them, and writes `status.vendors[]`: the `vendor` CLI and `provider`,
  the `secretRefs` queried, an `error` for keys that failed, and the `models` (`id`, `displayName`)
  the subsystem would route to that vendor. It refreshes when a replica becomes leader and then every
  `MODEL_CATALOG_REFRESH_SECONDS` (default 3600). The catalog is opt-in through the
  `deploy/components/model-catalog` kustomize component, which grants the controller `get` on the
  `agent-secrets` Secret and sets `MODEL_CATALOG_ENABLED=true`. The caller role can `get`, `list` and
  `watch` `modelcatalogs`, and `@re-cinq/agent-contracts` adds `AgentContractsClient.getModelCatalog()` with the
  `ModelCatalog`, `ModelCatalogStatus`, `VendorModels` and `ModelInfo` types. AgentDefinition models
  are not checked against the catalog. New reference page: *ModelCatalog CRD*.

- **`execution: batch` works for OpenAI models through the OpenAI Batch API.** A batch definition
  whose model routes to Codex (`gpt-*`, `o1`/`o3`/`o4*`, `*codex*`, for example `gpt-5-mini`) is
  submitted by the controller as a one-line JSONL file of `POST /v1/responses` calls (`/v1/files`,
  then `/v1/batches`) with the `OPENAI_API_KEY` entry of `resources.secrets`, shows
  `status.batchProvider: openai`, and is polled and cancelled like the other batches; cleanup
  deletes the batch's input, output and error files, since OpenAI batch objects cannot be deleted,
  treating a file already gone as deleted. A response that only refuses fails the run with the
  refusal text. Cleanup of an OpenAI or Anthropic batch now waits for a cancel to settle (the batch
  stays `cancelling`/`canceling` for minutes) instead of running right after it, keeping the
  `agents.re-cinq.com/batch-cleanup` finalizer meanwhile without counting failed attempts, up to 48
  hours after `startedAt`; before, a deleted or timed-out Anthropic batch's cleanup failed and an
  OpenAI batch's late output file was left behind.
  `status.output` and the sinks get the codex CLI's `exec --json` lines for a single-turn run
  (`thread.started`, `turn.started`, an `agent_message` item and `turn.completed` with `usage`, or
  `error` and `turn.failed`); there is no cost field, as the CLI has none. An `output.schema` is
  sent as a strict `json_schema` `text.format`. The Floor parses no codex events yet, so a codex
  run's text and usage do not reach it, CLI or batch. Opencode models are still rejected. The
  controller needs HTTPS egress to `api.openai.com` for OpenAI batch runs.
- **`execution: batch` works for Gemini models through the Gemini Batch API.** A batch definition
  whose model routes to Gemini (for example `gemini-3.1-flash-lite`) is submitted by the controller
  to `models/<model>:batchGenerateContent` with the `GEMINI_API_KEY` entry of `resources.secrets`,
  shows `status.batchProvider: gemini`, and is polled, cancelled and deleted like an Anthropic batch.
  `status.output` and the sinks get the gemini CLI's `stream-json` lines for a single-turn run
  (`init`, an assistant `message`, and a `result` with `status` and `stats`), so a consumer reads it
  like a gemini CLI run; there is no cost field, as the CLI has none. An `output.schema` is sent as
  `generationConfig.responseJsonSchema`. Opencode models are still rejected. The
  controller needs HTTPS egress to `generativelanguage.googleapis.com` for Gemini batch runs.
  A batch poll that errors is logged and retried until the batch timeout, which still fails the
  Agent or falls back to a Job.
- **`mcp_servers` take any number of secret-backed `headers` (http/sse) and `env` vars (stdio).**
  Each is `{name, ref}` with `ref` an `agent-secrets` key, injected as `MCP_<SERVER>_<NAME>` and
  referenced by every CLI, so servers that want `X-API-Key`, several headers, or a token in a
  stdio process's environment work without anyone logging in.
- **`resources.mcp_servers` now reach Codex and OpenCode runs**, not only Claude and Gemini.
  Codex gets them as `-c mcp_servers.<name>.…` overrides, OpenCode as the `mcp` key of its
  global config; `headers_secret` is referenced from the pod env as for the other CLIs, so the
  token never reaches argv or disk. New guide: *Connect MCP servers*.
- **An AgentDefinition can run as a provider batch request: `execution: batch`.** For Claude
  models the controller submits the rendered prompt to the Anthropic Message Batches API itself,
  at about half the price of the regular API, with no Job or pod. It polls the batch every
  `BATCH_POLL_SECONDS` (default 60) and writes the result to `status.output` as the same Claude CLI
  `stream-json` lines a single-turn run prints. `status.batchId`, `batchProvider`, `batchFallback`
  and `batchCleanupAttempts` record the batch. `batch.timeoutMinutes` (default 1440) bounds the wait;
  `batch.onTimeout: fail` fails the Agent with `batch timed out`, `fallback` cancels the batch and
  runs the same definition as a normal Job at full price. A batch is one model call, so a batch
  definition that sets tools, `max_turns`, repos, MCP servers, skills, a conversation,
  `output.watch`, the `exec` model or an opencode model, or an Agent that sets `spec.files`, fails the Agent with the
  field named. An `output.schema` is sent as structured output (`output_config.format` of type
  `json_schema`). `batch.maxTokens` (default 16000) sets the request's `max_tokens`, and a run with no
  model anywhere uses `claude-opus-5-5`. The `result` event's `total_cost_usd` is half the model's
  standard price for the reported tokens (Anthropic list prices as of 2026-10, exact model id match;
  `0` for a model not in the table), `usage` passes through cache token counts when present, and
  `thinking` blocks are dropped so the events read like the CLI's. An Agent's `spec.model` overrides the definition's model for the
  request and the model check, as it does for a Job. Under `concurrencyPolicy: Replace` a new batch
  Agent preempts the oldest run and submits its batch. The controller delivers the run's events to the
  definition's `output.sinks` in the usual envelope (no `pod` in `source`): `agent`/`started` on
  submit, the CLI lines through `output.select` and `agent`/`succeeded` or `agent`/`failed`
  (`reason: batch_failed`) when the batch ends, and a `batch_timeout` lifecycle event on a timeout
  (`failed` for `onTimeout: fail`, `running` for `fallback`). Each is sent after its status patch, at
  most once, and an http sink's `headers_secret` is read from `agent-secrets`. The `result` event
  carries `modelUsage` like the CLI's. Deleting an in-flight batch Agent cancels and
  deletes its batch through the `agents.re-cinq.com/batch-cleanup` finalizer;
  `controller_batch_cleanup_failures_total` on `/metrics` counts failed provider cleanups.

### Changed
- **Codex CLI pinned to 0.142.5.** A Codex run used to install whatever `chatgpt.com/codex/install.sh`
  called latest, so a CLI change such as 0.142 no longer reading `OPENAI_API_KEY` reached run pods
  without notice. The init now downloads the 0.142.5 `codex-package-<arch>-unknown-linux-musl.tar.gz`
  from the openai/codex GitHub release for `x86_64` or `aarch64`, checks its SHA-256 against the
  pinned value before unpacking, and links `codex` into `$HOME/.local/bin` as the installer did. A
  package with a different checksum, or any other architecture, fails the init. The init now also
  needs `sha256sum`, and installs `coreutils` if the base image lacks it. The version is the
  `codexCliVersion` constant, raised on purpose.
- **The Notification API documents a consumer contract for Claude, Gemini and Codex runs.** The
  reference lists, per vendor, the fields with their JSON types that both CLI and batch runs emit
  (Claude's `result` and `system` init, Gemini's `init`, `message` and `result`, Codex's turn and
  `agent_message` lines) and the lifecycle fields every vendor emits; the unit tests check it against
  recorded CLI runs and recorded batch results.
- **Batch execution is opt-in through the `deploy/components/batch` kustomize component.** It adds
  a Role with `get` on the `agent-secrets` Secret (that Secret only) and sets `BATCH_ENABLED=true` on
  the controller, which then reads the provider API key itself. The default install, including the
  release `install.yaml`, keeps the controller without any Secret access, and a batch Agent there
  fails with `batch execution is disabled on this controller`. Enable it with
  `components: [<deploy>/components/batch]` in your kustomization. If your cluster restricts egress
  from the controller, allow HTTPS to `api.anthropic.com`, `generativelanguage.googleapis.com` and
  `api.openai.com` for batch runs. Disabling batch with
  runs in flight fails those Agents with the same reason and an `agent`/`failed` sink event, and
  releases their `batch-cleanup` finalizer; their provider batches are left to finish and expire,
  and are still billed.

### Deprecated
- `mcp_servers[].headers_secret`: use `headers: [{name: Authorization, ref: <key>}]`. It keeps
  working unchanged.

### Fixed
- **`examples/run-agent.sh` with more than one `key=value` produced invalid YAML.** Each parameter
  lost its newline, so the documented bug-fixer command failed with `did not find expected key`.
  The new examples CI job caught it.
- **The init can download over https on a bare Debian or Ubuntu image.** When curl was
  missing, the init installed it with `apt-get install --no-install-recommends`, which skips
  `ca-certificates`. Every https download after that, from agent CLI installs to skills and input
  files, then failed with `curl: (77) error setting certificate file`. The init now installs
  `ca-certificates` with curl through apt, dnf and apk.
- **A failed gemini-cli download fails the init.** The Gemini install step ran its commands
  inside `command -v gemini || { … }`, where bash ignores `set -e`, so only the final `chmod`
  decided its exit status: a download or extract error still reported success and left a
  `gemini` wrapper pointing at a missing bundle, and the run failed later with a less clear
  error. The step now stops at the first failing command.
- **Release binaries are linked with lld, so their thread-locals can no longer alias.** The
  controller, `ai-agent-init` and `ai-agent-supervisor` in the published images were linked by
  the Rocky 9 builder's ld.bfd (binutils 2.35), which predates `SHF_GNU_RETAIN`: whenever LDC marks
  a `.tbss` section retained, it emits a second `.tbss` at the same address and two thread-local
  variables share storage, corrupting state in ways that depend on the build (a CI build of the
  supervisor lost all agent output this way). The images and the portable `ai-agent-init` build
  now link with lld, and the build fails if a binary has more than one `.tbss`
  (`scripts/check-tbss.sh`).
- **Codex runs now authenticate with an `OPENAI_API_KEY` key.** Current `codex exec` reads
  its key only from `CODEX_API_KEY` and sends no bearer at all (`401 Missing bearer`) when a
  definition mapped the key as `OPENAI_API_KEY`. A Codex run with an `OPENAI_API_KEY` entry in
  `resources.secrets` or `resources.env` and no `CODEX_API_KEY` of its own now also gets
  `CODEX_API_KEY` with the same value: a second `secretKeyRef` to the same `agent-secrets` key for
  a secret, the same literal for an env entry. Either name works; other vendors are unchanged.
- **A codex run that ends in `turn.failed` is reported `Failed` as soon as that line arrives.** The
  supervisor took only `turn.completed` as codex's final event, so a codex CLI that lingered after a
  failed turn kept the Job running until its deadline.
- **A gemini run whose `result` line says `"status":"error"` no longer reports success when the
  CLI has to be stopped after it.** The supervisor read a gemini `result` like a Claude one and,
  finding no `is_error`, took every gemini result as a success; when the CLI then lingered and was
  signalled, the Agent was reported `Succeeded`. It now reads `status`.
- **Invalid `resources.mcp_servers` now fail the Agent instead of being silently dropped.** An
  `exec` definition with MCP servers, a duplicate or empty server name, an `http`/`sse` server
  without `url`, a `stdio` server without `command`, a name other than letters, digits, `_`
  and `-`, or `sse` on Codex moves the Agent to `Failed` with the
  reason in `status.failureReason`, and no Job is created.

## v0.12.0

### Added
- **Multi-arch images: `ghcr.io/re-cinq/ai-agent-controller` and `ghcr.io/re-cinq/ai-agent` now
  ship for linux/arm64 as well as linux/amd64.** Each tag is an OCI index built natively per
  platform (no emulation) and cosign-signed recursively, so ARM clusters (Graviton, Ampere,
  Apple-silicon kind/minikube) pull the same digest-pinned `install.yaml`. The Dockerfiles pick
  the LDC toolchain and Claude CLI binary from `TARGETARCH`, so `docker buildx build --platform
  linux/amd64,linux/arm64` works for self-hosted registries too.

## v0.11.11

### Fixed
- **A Gemini run installs gemini-cli 0.62.0, not whatever npm calls `latest`.** 0.63.0
  added a taint check that runs after the policy: in a headless run it refuses any shell
  command whose flags appeared in an earlier command's output, with "Tool execution
  denied by policy." The bypass policy cannot allow it. A few minutes into a run,
  `grep -n`, `git -C` and test runs with `-t` were all refused, while flagless commands
  still ran. The version is now the `geminiCliVersion` constant, raised on purpose.

## v0.11.10

### Added
- **The controller's `/metrics` tells how runs end and how long they take.**
  `controller_runs_completed_total{phase,exit_code}` counts every terminal transition,
  `controller_run_duration_seconds{phase}` is a histogram from `startedAt` to the terminal
  patch, `controller_run_queue_seconds` a histogram of the wait from an Agent's creation to
  its Job, and `controller_run_failures_total{kind}` counts the runs that ended with a reason,
  by kind (`missing_ref`, `job_failed`, `output_unavailable`, `preempted`) rather than by message.
  A run failed for a missing reference never ran, so it is counted and not timed; a run
  preempted under the Replace policy is deleted at Running and gets no terminal status, so it
  appears only under `preempted`. The reconcile effect now carries the decision it applied, and
  `ObjectMeta` reads `creationTimestamp`.

## v0.11.9

### Fixed
- **A Gemini run under `permission_mode: bypass` can run every tool, whatever its approval
  mode.** `--yolo` left gemini-cli's built-in rules in charge of everything yolo did not cover:
  headless, they deny every shell command when the approval mode is not yolo, and plan mode,
  which the model may enter by itself, denies everything. A run saw `git diff` fail with
  `Tool execution denied by policy.`. The init now writes `$HOME/.gemini/bypass-policy.toml`,
  which allows every tool and denies only `ask_user`, and a bypass run's command loads it with
  `--policy` at user tier, above every built-in rule, together with `$HOME/.gemini/policies`, so a
  hook bundle's own policy files still apply. An `auto` run is unchanged.

## v0.11.8

### Fixed
- **A Gemini run waits up to 10 minutes for a model's first byte, not 60 seconds.**
  gemini-cli gives every request 60 s to start answering, and a thinking model on a large
  context often needs longer: the request failed with `fetch failed sending request` and the
  CLI resent the same context after a backoff, so one run sat through a dozen failures over
  many minutes. The init now writes `$HOME/.gemini/experiments.json` — the CLI's default
  request-timeout experiment flag set to 600 s — and the Gemini pod carries
  `GEMINI_EXP=/agent/.gemini/experiments.json`, the local experiments file the CLI reads.
  An `env` entry for `GEMINI_EXP` in the definition's `resources` replaces the default.

## v0.11.7

### Added
- **An Agent can override its definition's model for one run.** `spec.model` on an
  Agent replaces the AgentDefinition's `model` for that run everywhere the model is
  used: the vendor it selects (a `gemini-*` model runs gemini-cli), the CLI's model
  flag and the run's env. A caller that needs one run on a different model no longer
  needs a second recipe. Omitted, the definition's model applies as before.

## v0.11.6

### Fixed
- **A Gemini run can read and write the input files beside its clone.** gemini-cli
  confines its file tools to the directory it runs in, so every `read_file` /
  `write_file` of a run's input file was refused — "Path not in workspace: Attempted
  path `/workspace/plan.md` resolves outside the allowed workspace directories" — and
  the agent fell back to shell heredocs to edit its own deliverable. The adapter now
  passes `--include-directories /workspace`, the reserved mount the run's workspace
  volume already has, so the files the init downloads are readable and writable as
  files. Claude was never affected.

## v0.11.5

### Fixed
- **A clone GitHub refuses moments after the token was minted is tried again.** Fleet-wide,
  an init's broker-authenticated clone intermittently dies on `remote: Repository not
  found.` for a repo that exists, and the same clone succeeds seconds later — a token
  used within a moment of minting. The init now runs the git tool's whole step list
  again on failure, up to three times with a 5s→10s backoff; each repo's sequence
  starts with `rm -rf`, which is what makes the rerun safe. Tools that are not
  declared retryable keep failing fast.

## v0.11.4

### Added
- **An upload says how the agent exited.** A watched file's upload now carries
  `X-Agent-Exit-Code` with the agent's exit code. The file is read after the agent
  exits, whatever the outcome, so without it a receiver took a failed run's untouched
  file for its result.

### Fixed
- **A continued Gemini conversation runs instead of exiting 42.** The adapter passed the
  caller's conversation id to `--resume`, but gemini-cli only resumes a session id it
  issued itself, and it has no pin flag that combines with `--resume`. So every
  continued Gemini run exited with `FATAL_INPUT_ERROR` (42) before its first turn, with
  nothing on the transcript. It now resumes `latest`: the restored `.gemini` holds only
  the conversation being continued, and when nothing was restored `latest` starts
  fresh with a warning, which keeps the restore best-effort.

## v0.11.3

### Fixed
- **A Gemini run's MCP servers reach the CLI.** v0.11.2 wrote them to a file named by
  `GEMINI_CLI_SYSTEM_SETTINGS_PATH`, and gemini-cli refused it: its system scope must
  live in a root-owned directory, which the uid-1000 pod cannot arrange, so every
  Gemini run logged `Security Warning: Skipping system settings file` and started with
  no tools (#245). The init now merges `mcpServers` into the CLI's user settings,
  `/agent/.gemini/settings.json`, which is read without that check, by re-entering its
  own binary (`ai-agent-init mcp-settings <file> <servers>`: the slim init image has no
  jq, node or python). Every other key in the file survives, so a hook bundle's hooks and
  what the CLI persisted stay; `mcpServers` is replaced whole on every Gemini run, an
  empty object when the recipe declares none, so a server restored with a continued
  conversation never outlives its secret. The agent container no longer carries
  `GEMINI_CLI_SYSTEM_SETTINGS_PATH`, and a Station image's own `/etc/gemini-cli/settings.json`
  is loaded again.

## v0.11.2

### Fixed
- **A Gemini run gets the recipe's MCP servers.** `resources.mcp_servers` reached
  only the Claude adapter, which renders them into `--mcp-config`; gemini-cli has no
  such flag, so a Gemini run started with no MCP tools at all while the same recipe on
  Claude had them. The controller now also passes the servers to the init as
  `AGENT_MCP_SERVERS` (names and URLs only), a new `mcp` init tool writes them to
  `/agent/.ai-agent/gemini-settings.json`, and the agent container gets
  `GEMINI_CLI_SYSTEM_SETTINGS_PATH` pointing there. gemini-cli merges that scope's
  `mcpServers` by name over the user settings, so a hook bundle's file is left alone,
  and the file lives outside `.gemini`, so a continued conversation never restores an
  old one. The `Authorization` header is `${NAME}`, the variable the controller
  already injects for Claude, which gemini-cli expands when it loads its settings:
  the token never reaches disk.

## v0.11.1

### Fixed
- **An upload survives its receiver's rollout.** A watched file's upload that cannot
  connect, or is answered 408, 429 or 5xx, is sent again up to five times with
  backoff (1 s doubling to 8 s); any other non-2xx is a refusal and is sent once. It
  used to be sent once whatever happened, so a receiver restarting as the run ended
  lost the run its artifact.

## v0.11.0

### Changed
- **The Claude CLI is baked into the agent image, pinned.** The image now
  carries one Claude Code release (build arg `CLAUDE_CLI_VERSION`, with its
  `CLAUDE_CLI_SHA256` checked at build time; also the image label
  `io.github.re-cinq.ai-agent.claude-cli.version`), and the init copies it into
  the run's `$HOME/.local/bin` instead of downloading the latest release on every
  run. That removes the network fetch that dominated a Claude run's init, and
  every run of one image runs the same CLI; bumping it is an image release. An
  image without the baked copy still falls back to
  `curl -fsSL https://claude.ai/install.sh | bash`.

### Added
- **Input files by reference (`spec.files`).** An Agent can list
  `{path, url, headers_secret?}` entries; the init downloads each over
  http(s) into `WORKSPACE_DIR` after the repo clones and before the agent
  starts, creating parent directories. Only the references travel in the CR
  (as `AGENT_FILES`, on the init container only, with the header secrets they
  name), so a run's input can exceed etcd's object limit and a download
  credential never reaches the agent. A path escaping the workspace — by `..`,
  an absolute path or a symlink in a cloned repo — or a failed download fails
  the init, naming the path.
- **Watched files uploaded instead of inlined (`output.watch[].upload`).** A
  watch with `upload: {url, headers_secret?}` has its file POSTed as
  `application/octet-stream` to `url`, with `{agent}` and `{event}` expanded
  per run, and raises
  `{"kind":"file","event":…,"path":…,"uploaded":true,"bytes":N,"sha256":"…"}`
  instead of carrying `content`. Uploads are capped at 64 MiB (override with
  `MAX_UPLOAD_BYTES`) against the inline 128 KiB; a larger file reports
  `reason:"too-large"` and a rejected or unreachable upload
  `reason:"upload-failed"`. Watches without `upload` behave as before.
- **An `installed` lifecycle event for the agent CLI.** Right after the agent
  CLI's install step, the init emits
  `{"phase":"init","status":"installed","tool":"claude","version":"2.1.267","origin":"baked"}`.
  `origin` is `baked`, `downloaded`, or `present` (already on `PATH`). `version`
  is what the CLI's own `--version` reports, and is omitted when it cannot say.
  Only Claude reports so far.

## v0.10.14

### Added
- **Per-vendor hook bundles from the registry.** When `resources.skills_source`
  is set, the init now also fetches `<source>/hooks/<vendor>.tar.gz` for the
  vendor the run's model routes to (`claude`, `codex`, `gemini`, `opencode`)
  and extracts it relative to `$HOME`. Hooks are vendor-native config (Claude
  Code reads `.claude/settings.json`, Codex `.codex/`, Gemini
  `.gemini/settings.json`, OpenCode its plugin dir), so the subsystem
  translates nothing: one fetch mechanism for every vendor, the content stays
  with the registry. Runs after the skills tool, so a Claude bundle's
  `.claude/settings.json` wins over the flat `<source>/settings.json`. A
  registry with no bundle for the vendor leaves the run without org hooks,
  never failed.

## v0.10.13

### Changed
- **Runtime names no longer carry a consumer's name.** The clone's fallback
  token file is now `<clone>/.git/agent-token`, the extraheader include is
  `<clone>/.git/agent-auth.gitconfig`, and the init re-exports the
  conversation registry credential as `AGENT_CONVERSATION_CREDENTIAL`. All
  three are written and read inside one pod, so a running pod is unaffected.
  `@re-cinq/agent-contracts` now server-side-applies as field manager
  `agent-contracts`. With `force`, it takes over the fields the previous
  manager held.

### Added
- **Git credentials from a broker, minted when git asks.** An Agent whose
  `parameters` carry `git_credential` and `git_credential_url` gets them as
  `AGENT_GIT_CREDENTIAL` / `AGENT_GIT_CREDENTIAL_URL` (controller-owned; a
  recipe cannot override them). The clone's credential helper then POSTs
  `{"repo":"<owner>/<name>"}` to the broker under that run credential and
  answers git with the token it returns. That token is scoped to the one repo,
  minted at that moment, and never in an argv or a config file. The helper is
  persisted into the clone, so a push hours later asks again instead of
  presenting a token that has since expired. For an https
  origin the broker's token is also written as the clone's extraheader
  include, so Gemini, which empties `credential.helper`, can still push.
  Only a plain GitHub `owner/name` is ever spliced into the helper script. Any
  other repo clones the way it would without a broker. `curl` joins the init's
  auto-installed prerequisites. Without the two parameters nothing changes, and
  `token_secret` works as before.

## v0.10.12

### Fixed
- **Gemini pods still could not push after v0.10.11.** The Gemini CLI runs
  every shell command with `GIT_CONFIG_*` env entries that set an empty
  `credential.helper` (resetting the list) and point global/system config at
  `/dev/null`. It does this unconditionally, with no setting to turn it off.
  Env config outranks repo config, so the clone's persisted helper was wiped
  before git asked it. That is why the v0.10.11 token-file fallback could not
  help: `git push` from a Gemini agent still died on "could not read
  Username… terminal prompts disabled". The init now also
  persists the token as an `http.https://<host>/.extraheader`
  (`AUTHORIZATION: basic base64(x-access-token:<token>)`, the mechanism
  `actions/checkout` uses), which Gemini does not override. It is scoped to
  the clone's own https origin and lives in a 0600 file under `<clone>/.git/`,
  pulled in by `include.path`. The shell builds it from the env var,
  so the token is never in an argv and `.git/config` still never holds it.
  The helper and the token file stay; `base64` joins the init's
  auto-installed prerequisites.

## v0.10.11

### Fixed
- **Gemini pods finished their round and could not push.** The clone's
  credential helper reads the token from an env var by name — sound when
  git's child inherits the environment, which Claude's shell tool does.
  Gemini's `run_shell_command` spawns children with a scrubbed environment,
  so `$NAME` expanded empty and every push died on "terminal prompts
  disabled" with the work complete and the branch undeliverable.
  The init now also writes the token to a file under `<clone>/.git/` (0600 before a byte lands, uncommittable inside
  `.git`, wiped by the re-entrant clone, chowned with the workspace) and the
  persisted helper falls back to it: `password=${NAME:-$(cat <file>)}`. The
  env stays the primary path; the clone-time helper is unchanged.
- **A model-less Gemini recipe fell back to a retired model.** The vendor's
  default was `gemini-2.5-flash`, which Google no longer serves to new users
  ("no longer available… use gemini-3.1"); the fallback is now
  `gemini-3.1-flash-lite`.
- **`@re-cinq/agent-contracts` 0.10.10 never reached npm.** The v0.10.10 release
  commit truncated the package's `package.json` and lockfile to zero bytes, so the
  tag-driven publish (and CI on main) failed. Both files are restored at 0.10.10 and
  the package is published from main by a manual run of the publish workflow.

## v0.10.10

### Fixed
- **Headless Gemini runs died on the workspace-trust gate.** Trust is a
  separate gate from approvals: a run pod's freshly-cloned workspace is
  "untrusted", and the CLI refuses to start there headless — `--yolo` does not
  cover it (exit 55). The adapter now always passes `--skip-trust`: the run
  pod is the trust boundary, a container that exists only for this run,
  working on the recipe's own clone. Verified against the real CLI: the full
  production invocation returns a stream-json `result: success`.

## v0.10.9

### Fixed
- **The Gemini CLI installer fetched a URL that does not exist.** v0.10.8's
  `GeminiSetup` piped `https://dl.google.com/gemini/install.sh` to bash, but
  Google ships no curl installer for gemini-cli — the URL 404s, so every
  gemini-model run failed at init (`curl: (22)`) before the agent container
  ever started. The installer now fetches the `@google/gemini-cli` npm
  tarball directly (it is a dependency-free self-contained bundle), extracts
  it with tar — which the debian-slim init image has, unlike node/npm — and
  drops a `node` wrapper into `$HOME/.local/bin`, resolved at run time in the
  main container, which is the one that has node. Verified end to end against
  debian:bookworm-slim (install) and node:22-bookworm (execution).

## v0.10.8

### Added
- **Support for Google Gemini CLI (`@google/gemini-cli`) as a pluggable agent vendor.**
  This includes the new `GeminiAgent` adapter and the dynamic `GeminiSetup` installer, which
  automates the installation of the `gemini` CLI via its official curl script. The adapter
  maps model parameters (`gemini-*` models), permission bypass modes (via `--yolo`),
  and conversation session state resumption (via `--resume`) to their native CLI options.

## v0.10.6

### Fixed
- **A cloned repo carried no way to authenticate, so an agent could commit but never
  push.** The clone's credential helper rode `-c` flags, which live for that one
  invocation — nothing persisted, and `repoUrl` strips any credentials from the url by
  design (#117). An agent that finished its work therefore found out at push time that
  it had no credential, and downstream the run looked *successful* with an empty branch.
  The helper is now written into the clone's own config right
  after cloning, so every later git command in that repo authenticates the same way the
  clone did. Config-scoped, not global: a second repo in the same workspace does not
  inherit another's token. What lands in `.git/config` is the helper script with
  `$NAME` unexpanded, so the file names the environment variable and never holds the
  secret — the same posture the clone argv already had.

## v0.10.5

### Fixed
- **Already-terminal Agents were never pruned**, so history limits only held while the
  controller was alive to observe each completion: `pruneHistory` fires on a run's
  terminal *transition*, and a CR that is already Succeeded/Failed at startup never
  transitions again. On a controller that kept restarting the pile only grew — 2,657
  accumulated CRs drove a production controller into CrashLoopBackOff, each startup
  sync slower than the last. The startup/poll sync now runs a
  prune sweep over every Station's history limits BEFORE the reconcile pass, so the
  inventory shrinks to the configured limits no matter how it got big. Per-Station
  error containment; a standby or a replica that loses leadership mid-sweep never
  deletes.

## v0.10.4

### Changed
- The agent runtime image `ghcr.io/re-cinq/ai-agent` is now **public**, so the published
  `install.yaml` is installable by anyone: `kubectl apply -f .../releases/latest/download/install.yaml`
  stands the subsystem up on any cluster with no registry, credentials or from-source build
  of your own. The controller image was already public; the runtime image the controller
  injects into every run pod was not, so an install outside the org stood the controller up
  and then failed every run with `ImagePullBackOff`. The install docs, README and
  prerequisites no longer route third-party users through building their own images, and the
  release-time pin script now keeps every version reference in those pages current instead of
  leaving them to drift.

### Fixed
- Conversation state **never saved on a Station whose base image has no `tar`** — and
  `amazonlinux:2023`, one of the supported bases, has none. The supervisor shelled out
  to `tar -czf`, so on such a base the archive step failed while the run still reported
  success: the next run restored nothing. The supervisor now writes the ustar + gzip
  archive itself through zlib, which it already links, so a save depends on nothing the
  Station's base image might omit. The wire format is byte-compatible, so the restore
  half and any stored archive are untouched — and the itest now has a real GNU tar
  extract what the supervisor wrote, on every distro that ships one.

  The cross-distro suite had been reporting this failure since v0.9.0 by hanging: the
  test waited on a POST that could never arrive, with no deadline of its own and no
  `timeout-minutes` on the job, so each run burned GitHub's full 6-hour default and
  then said nothing. Both bounds are now set.

## v0.10.3

### Fixed
- `resources.conversation` restore answered **401** for a third reason, and this one
  was the actual bug: **a shell does not propagate an environment variable whose name
  is not a valid shell identifier.** The credential's variable is named after a
  Kubernetes secret key (`agent-events-auth`), so no child of `sh -c` — including
  `printenv` — can ever read it, whatever the syntax. The init now resolves the value
  itself with getenv, where a name is just a string, and exports it to each step under
  a shell-safe name (now `AGENT_CONVERSATION_CREDENTIAL`). v0.10.1 and v0.10.2 each corrected the SYNTAX of a read
  that was impossible; both were true and both still 401'd.

## v0.10.2

### Fixed
- `resources.conversation` restore answered **401** a second way. The credential env
  value is a COMPLETE HEADER LINE (`Authorization: Bearer …`) — the shape
  `sinkHeaders` parses on the upload side — and the restore step prefixed its own
  `Authorization: `, sending the header twice. v0.10.1 fixed the dashed-name half of
  this; both produced an identical 401, so the second was invisible until the first
  was gone.

## v0.10.1

### Fixed
- Resuming a conversation **failed the whole run**. The claude adapter emitted
  `--resume <id> --session-id <pin>`, and the CLI refuses that pair unless
  `--fork-session` is also given — it exits non-zero before the agent starts, so a
  resumed round died rather than merely losing its history. Forking is the intent
  (each run leaves the one it continued intact, so a caller can go back to it), so
  the flag is now declared whenever both ids are present.
- `resources.conversation` restore always answered **401**. The init step read the
  credential with shell expansion (`$agent-events-auth`), but that env var is named
  after a Kubernetes secret key and those routinely contain dashes — `$agent` is
  unset, so the header went out as `-events-auth`. It now reads the value with
  `printenv`, and the var's NAME rides the env too rather than the command string.
  The upload half was never affected (the supervisor resolves the name in D), so a
  run saved its state correctly and the next run silently failed to restore it —
  continuity that looked wired end to end and remembered nothing.

## v0.10.0

### Added
- `spec.resources.conversation` lets a run continue a previous one instead of starting
  a fresh conversation every time. The init restores the prior run's state before the
  agent starts, the adapter resumes it, and the supervisor archives this run's own
  state and POSTs it back — so a caller can carry context across runs rather than
  re-describing the past in every prompt.

  The interface is vendor-neutral, and checking the real CLIs rather than assuming they
  resemble Claude shaped it twice: Claude appends `--resume <id>` before the `--`
  terminator while Codex makes resume a SUBCOMMAND taking the prompt as a positional,
  so the id is a parameter of `Agent.command()` and each adapter decides where it goes;
  and Claude writes `.claude/projects/<cwd-slug>/<id>.jsonl` while Codex writes
  `.codex/sessions/<YYYY>/<MM>/<DD>/rollout-<timestamp>-<id>.jsonl` — a path that cannot
  be derived from the id — so state is addressed as a DIRECTORY (`Agent.stateDir()`)
  and restored/saved as an archive, which also handles multi-file formats for free.

  State is saved under `pin` rather than the id being resumed, making each run a FORK:
  the run it continued is left intact and independently resumable, so a caller can go
  back to an earlier run rather than only ever the latest. `pin` requires a CLI that
  accepts a chosen id (`Agent.pinConversationArgs`) — Claude does, Codex does not, and
  an adapter reports that by returning empty rather than appearing to support it.

  Everything on the path is best-effort: a missing or unreachable archive leaves the run
  with a fresh conversation, and a failed save costs the NEXT run its continuity, never
  this one its result. (#188)

## v0.9.0

### Added
- `spec.output.watch` lets a recipe declare the files a run is expected to produce:
  `{event, path}` pairs that the supervisor reads once the agent exits, raising each as
  a named `{"kind":"file"}` event carrying the file's contents on the run's normal
  sinks. The subsystem streams what an agent *says*, so an agent whose deliverable is an
  artifact had no way to hand it back — callers were reduced to asking the model to
  repeat the file as its closing message, which puts an LLM in the delivery path of a
  deterministic step and silently yields nothing when the model summarises instead. The
  event is raised *before* the terminal `agent/succeeded|failed` event, so a consumer
  that treats that as end-of-stream still receives it. A declared file the agent never
  produced still raises its event carrying `reason: "missing"`, so a consumer learns the
  run delivered nothing rather than waiting on an event that never comes; oversized
  (>128 KiB) and unreadable files report the same way, and a path escaping
  `WORKSPACE_DIR` is refused. (#188)

### Notes
- `@re-cinq/agent-contracts` goes to 0.9.0 carrying the generated `OutputWatch` type
  and `OutputSpec.watch`. This is the reason to cut now: a consumer cannot declare an
  artifact against types that do not have the field, so the capability is unreachable
  from TypeScript until this publishes.

## v0.8.1

### Fixed
- The supervisor now has its own run deadline, injected as `AGENT_DEADLINE_MS` a fixed
  margin inside the Job's `activeDeadlineSeconds`. An agent that neither exits nor emits
  a terminal event left the supervisor waiting until the kubelet killed the pod at the
  Job deadline — which took the terminal `agentExit` event with it, so a wedged run just
  stopped, with no terminal event for a consumer to act on. The supervisor now forces the
  agent down (SIGTERM, then SIGKILL) and still reports, exiting 124 (#48).
- The agent's stderr is captured and forwarded to the pod log tagged `[agent]`, instead
  of being inherited raw. It is where a CLI prints auth failures, rate limits and stack
  traces, and inherited it interleaved with the JSONL event stream the controller caps
  into `status.output`, where a consumer could not tell a crash trace from a malformed
  event (#47).
- The supervisor itest harness drains stdout and stderr concurrently. Reading stdout to
  EOF first deadlocks once the supervisor's stderr fills its 64 KiB pipe buffer — it
  blocks on that write, so stdout never reaches EOF and neither stream completes. Latent
  while the supervisor barely used stderr, and a hang the moment it began forwarding the
  agent's; part of (#127).
- `check-contracts-version.sh` fails a `v*` tag whose
  `packages/agent-contracts/package.json` version does not match it. The npm version is
  committed, not derived, so a release PR that forgot the bump republished an existing
  version — npm rejected it with an error that reads like an auth failure, and v0.5.0
  through v0.7.0 all shipped images while npm stayed on 0.3.0 (#139).

### Notes
- `@re-cinq/agent-contracts` is republished at **0.8.1**. The generated types are
  unchanged from 0.8.0 — the version tracks the release tag, which is what the new
  `check-contracts-version.sh` enforces.

## v0.8.0

### Added
- A skills seam on the recipe: `resources.skills` (names) and `resources.skills_source`
  (a registry base URL). Stations ran headless `claude --print` with no skills and no
  hooks; now the init container's `SkillsTool` fetches `<source>/settings.json` (the
  org's session hooks) and `<source>/<name>.tar.gz` per named skill into the run's
  `$HOME/.claude`, plus the cloned repo's own `.claude/skills`. `HOME=/agent` is where
  headless claude auto-loads user scope trust-free — project scope under cwd `/` never
  fires. The Claude adapter emits `--settings /agent/.claude/settings.json` through a
  shared `kube.bundle` path so the flag cannot drift from the stager. The recipe
  declares intent and each adapter realizes it, so the seam stays agent-agnostic (#180).

### Changed
- Skills and settings are **fetched**, never baked. An earlier cut of #180 shipped a
  bundle inside the agent image; the subsystem must stay consumer-agnostic, so nothing
  org-specific lives in the image now. The registry URL is read from
  `$AGENT_SKILLS_SOURCE` at run time so a recipe URL never enters the shell command,
  and skill names are re-validated against injection before use (#180).

### Notes
- `@re-cinq/agent-contracts` is republished at **0.8.0**, carrying the generated
  `skills` / `skills_source` fields.

## v0.7.0

### Added
- `AgentDefinition.resources.mcp_servers` is actually wired into the run — it was
  modeled but never injected, so a pod never saw the MCP tools its recipe declared.
  The Claude adapter now renders the entries into an inline `--mcp-config` JSON plus
  `--strict-mcp-config` (the pod's cwd is `/`, so project-dir auto-load never fires),
  and `runEnv` injects each `headers_secret` as a `secretKeyRef` env from
  `agent-secrets`. An http/sse `Authorization` value is a `${ENV}` reference Claude
  expands at runtime, so the token never rides in argv; both sides derive the same
  shell-safe name through `headerEnvName` (`tools-mcp-auth` → `${TOOLS_MCP_AUTH}`)
  because `${}` expansion rejects the hyphens a secret key allows (#177).
- A contributor on-ramp: root `CONTRIBUTING.md` (toolchain table, everyday commands,
  integration-test tiers) and a root `Makefile` as the single dev entry point —
  `make help` lists targets, and CI's main job now runs the same
  `make test / build / drift / itest` it documents. `make hooks` installs a pre-push
  hook running the generated-code drift checks locally (#175).
- `scripts/ctest-init-portable.sh` extracts the init-container cross-distro test out
  of CI-only workflow YAML so it runs locally too; the supervisor container workflow
  now calls `ctest-supervisor.sh` (new `STAGE_DIR`/`BUILD_ONLY`/`SKIP_BUILD` knobs)
  instead of carrying an inline copy that had already drifted (#175).

### Changed
- The toolchain is pinned: CI builds with `dmd-2.111.0` instead of a floating
  `dmd-latest`, `dub.json` declares a compiler floor (frontend >= 2.094, bullseye's
  LDC 1.24), and Node standardizes on 22 across CI with `.nvmrc` files (#175).

### Fixed
- `disallowedTools` is emitted in every permission mode, not just the non-bypass ones.
  Bypass only skips the interactive prompts — it must never silently re-enable a tool
  the recipe explicitly denied, which matters now that a pod can hold live MCP tools
  (a recipe can deny a task-spawning MCP tool so a run cannot spawn more
  tasks) (#177).
- The README's documentation links pointed at the retired
  `glowing-garbanzo-y7ek98q.pages.github.io` hostname and omitted the site base, so
  every link 404'd; they now target https://re-cinq.github.io/ai-agent-subsystem/ (#175).

### Security
- Run pods: `enforceNoHostEscapes` rejects a Station pod template that smuggles a node
  escape through the preserve-unknown-fields passthrough — host namespaces, `hostPath`
  volumes, or a privileged container — before the spec reaches the kubelet. The init
  container drops ALL capabilities and adds back only
  CHOWN/DAC_OVERRIDE/FOWNER/SETUID/SETGID, with `allowPrivilegeEscalation: false` and
  runtime-default seccomp; it still runs as root to provision the workspace (#176).
- CI: least-privilege `permissions: contents: read` across the workflows, and
  `images.yml`'s publish job now requires the triggering CI run to belong to this
  repo's own `main`. A fork PR's `workflow_run` carries the fork's branch name, so
  without the `head_repository` guard a fork branch named `main` could have its commit
  built, pushed to GHCR, and cosign-signed with our OIDC identity (#176).
- Deploy: the namespace enforces Pod Security Admission `baseline` (warn/audit
  `restricted`), the controller image is pinned inline by digest so a bare
  `kubectl apply -f` is safe, and agent egress now excludes the CGNAT
  `100.64.0.0/10` range used by GKE/EKS. External model APIs, git forges and
  registries stay reachable — a legitimate run is unaffected (#176).

### Notes
- `@re-cinq/agent-contracts` is republished at **0.7.0**. The package version had been
  stuck at 0.3.0 while the generated types moved on, so every tag since published
  nothing; the version now tracks the release tag.

## v0.6.2

### Fixed
- stdout (pod logs, and the `Agent.status.output` capped from them) now carries the
  bare event line; the `{"source", "event"}` attribution envelope is applied only at
  sink delivery, where streams from many pods merge. Wrapping stdout leaked the
  envelope into `status.output`, whose downstream parsers expect the tool's own
  claude-style result line — a review could record its verdict while its findings
  never parsed. `wrapEvent` now enforce-throws when asked to wrap an already-wrapped
  line, so the envelope can never nest (#171).
- The supervisor itest asserts the new contract — stdout events carry no source ids
  and no envelope; the file/http sink checks keep covering ids-on-sinks (#172).

## v0.6.1

### Fixed
- Run pods now carry `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"`, so a
  cluster-autoscaler node scale-down no longer evicts a live run mid-flight — with
  `backoffLimit: 0` a single eviction failed the whole attempt with
  `BackoffLimitExceeded` and no output. Station-supplied pod annotations are
  preserved (the run's stamp wins on its key) (#168).

## v0.6.0

### Fixed
- The run pod now shares a `workspace` volume between the init and agent containers —
  previously the clone landed in the init container's own filesystem layer and vanished
  when init exited, so the agent found no repo (#164).
- The init container hands `$HOME` and the workspace to the agent uid/gid after
  provisioning. fsGroup only chowns volume roots at mount; everything init (root) created
  was root-owned 0755, so the agent could neither write its HOME (Claude Code fails on
  `mkdir $HOME/.claude/session-env`) nor edit the cloned repo (#164).
- The first repo credential is also injected as `GH_TOKEN` — the per-task key carries a
  run-scoped name, so `gh` ran unauthenticated and 404'd on private repos (#164).

## v0.5.1

Re-release of v0.5.0 with **no code changes**. The v0.5.0 tag could not carry a GitHub
Release (an immutable-release tag collision), so the digest-pinned images and
`install.yaml` ship under v0.5.1 instead. Pin consumers to the v0.5.1 digests.

## v0.5.0

### Changed
- Migrated all JSON handling from `std.json` to `vibe.data.json`; CRD parsing is now a
  single lenient policy (`CrdPolicy` + `@optional`/`@wire`) so it cannot drift (#97).
- Agent-CLI installation is abstracted behind `AgentSetup` (claude / codex / opencode) (#96).

### Fixed
- A repo's `token_secret` is now injected as a `secretKeyRef` env of the same name, so the
  init container's `git clone` authenticates. It was serialised into `AGENT_REPOS` as
  metadata but never materialised as an env var, so every clone ran with an empty token and
  failed `remote: Invalid username or token` — stalling the assembly-line walk (#160).
- The controller surfaces non-200 watch responses instead of spinning in a silent dead
  loop (#94), and the inform, poll and election loops now contain library-level `Error`s
  so one bad interaction can't crash the HA controller (#92).
- History pruning is scoped per Station rather than across the whole namespace (#91), and
  CRD spec parsing is generated from the structs so it cannot drift from the schema (#90).

## v0.3.0

### Added
- **`@re-cinq/agent-contracts`** — a published TypeScript package with the
  `Agent` / `Station` / `AgentDefinition` types **generated from the D CRD structs**
  (`packages/tsgen`, the same `agentcore.crds` model `crdgen` reads) plus a thin,
  transport-injected client (`createAgent` / `getAgent` / `findAgents` /
  `applyAgentDefinition` / `applyStation` / `waitForAgent`). The CRDs remain the
  source of truth; the generated types cannot drift (CI runs
  `scripts/check-contracts-drift.sh`).

### Notes
- The controller + agent images are republished at `v0.3.0` (digest-pinned, signed).
- Consumers (e.g. an orchestrator and a web UI) import `@re-cinq/agent-contracts@0.3.0`
  instead of re-declaring the resource shapes.

## v0.2.0
- Released container images (controller + agent), signed with cosign + SBOM/SLSA.

## v0.1.0
- Initial release of the ai-agent-subsystem operator.
