---
title: Agent runtime
description: "The injected-kernel model: how the Job Pod is assembled and how the supervisor runs the agent."
---

This page describes what happens *inside* the Pod once the controller has created a Job. The design
goal is that Stations stay simple: they bring a base image, and the controller injects everything the
agent needs.

## The injected-kernel model

```mermaid
flowchart TB
    subgraph POD["Agent Pod (restartPolicy: Never)"]
        direction TB
        INIT["initContainer: ai-agent-init"] -->|"clone repos + download files + install CLI + supervisor"| VOL[("emptyDir: /agent")]
        VOL --> MAIN["main container<br/>entrypoint = supervisor"]
        MAIN --> PROC["agent process"]
        CREDS[("credentials volume")] -.-> MAIN
    end
    INIT --> NOTIFY["init events → sinks"]
    PROC --> STDOUT["stdout → pod logs → status.output"]
    PROC --> HTTP["http sink (optional)"]
```

1. **Init container** (`ai-agent-init`) prepares the shared `emptyDir` mounted at `/agent`: it clones
   the recipe's repos into the workspace, downloads the Agent's input `files` there, installs the agent CLI (by default, Claude comes from the copy baked into the agent image),
   and self-bootstraps any missing prerequisites. See [The init container](#the-init-container).
2. **Main container**: the Station's container, with its command overridden to run the supervisor
   from `/agent`. Because the runtime is glibc-linked, the Station base image must be glibc-based.
3. **Security context**: the init container runs as **root** so it can install packages; the main
   container runs as a non-root user (`runAsNonRoot`, fixed UID/GID, `fsGroup`). Both share `HOME`
   inside `/agent`, and `$HOME/.local/bin` (where the CLI installer drops `claude`) is on the main
   container's `PATH`.

## What the controller injects into the container

The Job builder sets the container's **command** to the supervisor followed by the agent argv, built
by the agent adapter from the recipe (see [Pluggable agents](#pluggable-agents)), and injects a few
environment variables:

- `AGENT_SINKS`: the recipe's `output.sinks` as JSON (`http` + `file` destinations).
- `AGENT_NOTIFY_URL`: shorthand for a single `http` sink.
- `AGENT_PARAMETERS`: the run parameters as JSON, when present.
- `AGENT_REPOS`: the recipe's `resources.repos` as JSON, for the init container to clone.
- `WORKSPACE_DIR`: where the init container clones repos (defaults to `/workspace`).
- `AGENT_FILES`: the Agent's `spec.files` as JSON — **init container only**, together with the
  `headers_secret` keys those entries name, so a download credential never reaches the agent.
- `AGENT_WATCH`: the recipe's `output.watch` as JSON (including any `upload`), for the supervisor.
- `TARGET_REPO` / `BRANCH_NAME`: set when the Agent provides them.
- `AGENT_DELIVERY`: the [pull request delivery](../tasks/open-pull-requests.md) plan as JSON (repo,
  branch, base, rendered title, clone and outbox paths), when the recipe has `delivery.pullRequest`.
  It names the token's variable but never holds the token.
- `AGENT_NAME` / `STATION_NAME` / `TASK_ID`: the run's identity, stamped onto every event.
- `POD_NAME` / `POD_NAMESPACE`: the pod's identity, from the downward API.
- `PATH` / `HOME`: pointed at the injected bundle and home directory.

It also sets default resource requests/limits and an `activeDeadlineSeconds` derived from the
Station's `deadlineMinutes`.

## The init container

`ai-agent-init` runs before the supervisor and provisions the environment from what the recipe
declares, never from hardcoded policy. It runs a list of **tools** in order; each tool decides for
itself whether the run needs it:

| Tool | Active when | Does |
| --- | --- | --- |
| `supervisor` | always | copies the supervisor binary baked into the agent image into `/agent/bin`, so the main container can exec it as PID 1. Idempotent across init retries. |
| `git` | `resources.repos` is non-empty | clones each repo (full history) into `WORKSPACE_DIR`, checking out its `ref` (branch, tag, or SHA). Re-entrant across init retries. Private repos authenticate with `token_secret` (below). |
| `files` | the Agent's `spec.files` is non-empty | downloads each file with `curl -fsSL` (http/https only) straight to its path under `WORKSPACE_DIR`, creating parent directories. Runs right after `git`, because a clone replaces its destination and would delete a file written earlier, and before the workspace is handed to the agent's uid, so the files are the agent's. A path escaping the workspace (lexically, or through a symlink in a cloned repo) or a failed download fails the init, naming the path. Path, url and header ride as positional arguments and stdin, never shell text or argv. |
| the agent CLI (`claude`, `codex`, `gemini`, `opencode`, `pi`, `exec`) | always; *which* CLI comes from the recipe's `model` (same routing as [pluggable agents](#pluggable-agents)) | installs the one CLI the run's model routes to, at the version the `agent-subsystem-versions` ConfigMap names (see [Choose CLI versions](../../tasks/choose-cli-versions/)). The controller passes that version to the init as `AGENT_CLI_VERSION`; without it, the init uses the default compiled into it. Picking the installer from the same routing that picks the adapter means "install X" can never drift from "run X". Claude at its default version needs no download: the agent image bakes that release (its `CLAUDE_CLI_VERSION` build arg, also the image label `io.github.re-cinq.ai-agent.claude-cli.version`), which the init copies into `$HOME/.local/bin`. Another version, or an image without the baked copy, downloads the release from `downloads.claude.ai`. Codex (default 0.167.1) is downloaded as the statically linked musl release package for the pod's architecture (`x86_64` or `aarch64`) from the openai/codex GitHub release, gemini-cli (default 0.62.0) as its npm tarball, OpenCode (default `latest`) through its official installer, and Pi (default 1.10.0) as the release archive for the pod's architecture from the earendil-works/pi GitHub release, unpacked under `$HOME/.local/share/pi` and linked into `$HOME/.local/bin`. Pi's build links against glibc, so it does not run on a musl image such as Alpine. Claude, Codex, Gemini and Pi downloads are refused unless their checksum matches; a Pi version other than the default is checked against the release's `SHA256SUMS`. The init then emits an `installed` [lifecycle event](../reference/notification-api.md#lifecycle-events) carrying the CLI's `version` and its `origin` (`baked`, `downloaded`, or `present` when the image already had it on `PATH`). |
| `skills` | always (the repo's own `.claude/skills`); the registry half when `resources.skills_source` is set | stages skills into the run's `$HOME/.claude` so headless `claude --print` auto-loads them user-scope: the cloned repo's own `.claude/skills`, then the registry's `settings.json` (session hooks), then each name in `resources.skills` fetched as `<source>/<name>.tar.gz`; finally copies them all into `$HOME/.agents/skills` for Gemini CLI and Codex. Best-effort — an unreachable registry never fails the run. |
| `hooks` | `resources.skills_source` is set | fetches `<source>/hooks/<vendor>.tar.gz` for the vendor the model routes to and extracts it relative to `$HOME`. Hooks are vendor-native config (Claude Code `.claude/settings.json`, Codex `.codex/`, Gemini `.gemini/settings.json`, OpenCode its plugin dir, Pi `.pi/agent`), so nothing is translated: one mechanism per vendor, content owned by the registry. After `skills`, so a Claude bundle's `settings.json` wins over the flat one. Best-effort — no bundle for this vendor means no org hooks, not a failed run. |
| `conversation` | `resources.conversation` names both a `source` and an `id`, and the vendor has a state directory | restores the prior run's state archive into the vendor's own state dir under `$HOME`, so the agent resumes that conversation instead of starting fresh. Best-effort: a missing archive leaves the run with a fresh conversation. See [continuing a conversation](#continuing-a-conversation). |
| `mcp` | the model routes to a vendor whose CLI reads MCP servers from a settings file rather than a flag (Gemini, OpenCode, Pi) | merges `resources.mcp_servers` into the CLI's user settings under the vendor's key, replacing that key whole and leaving every other key alone. For Gemini that is `mcpServers` in `/agent/.gemini/settings.json`, with `httpUrl` for http, `url` for sse and `command` + `args` for stdio; for OpenCode it is `mcp` in `/agent/.config/opencode/opencode.json`, with `remote` (`url`, `headers`) for http and sse and `local` (`command` argv) for stdio; for Pi it is `mcpServers` in `/agent/.pi/agent/mcp.json`, with `url` (and `headers`) for http and `command` + `args` for stdio, each server set to `"exposure":"direct"` so its tools are offered to the model by name. Pi does not speak sse, so a recipe with an sse server fails before any Job. The step re-enters the init binary (`ai-agent-init mcp-settings <file> <key> <servers>`), since the slim init image has nothing that can merge JSON. The user scope is the one gemini-cli loads without its root-ownership check, which its system scope (`GEMINI_CLI_SYSTEM_SETTINGS_PATH`, what v0.11.2 used) applies and a uid-1000 pod cannot pass. The tool runs last, after the hook bundle and a restored conversation have landed in `.gemini`, so a bundle's hooks in that file survive and a server a previous run declared is replaced — with an empty `mcpServers` when this recipe declares none, so it never outlives its secret; OpenCode's `mcp` key is reset on every run the same way. Each `headers` entry becomes a header whose value references the pod env var the controller injects (`MCP_<SERVER>_<NAME>`), and a legacy `headers_secret` becomes an `Authorization` header referencing the env var it has always used (the secret key upper-cased, non-alphanumerics folded to `_`, e.g. `tools-mcp-auth` → `TOOLS_MCP_AUTH`); either is the same variable Claude's `--mcp-config` uses (`${NAME}` for Gemini and Pi, `{env:NAME}` for OpenCode, which also gets `oauth: false`); the CLI expands it from the pod env when it loads the file, so the credential never reaches disk. A stdio server with `env` entries is launched, for every vendor, as `sh -c 'export NAME="$MCP_<SERVER>_<NAME>" …; exec "$0" "$@"' <command> <args>`, so it sees each secret under the name it expects (Codex additionally whitelists the variables with `env_vars`). Claude and Codex need no step: their adapters pass the servers on the command line (`--mcp-config`, and `-c mcp_servers.<name>.…` overrides with `env_http_headers` naming the variable). A headless Gemini run can only call the tools under `permission_mode: bypass` (`--yolo` plus the bypass policy below), since the Gemini adapter maps no allowed-tools list. A failed write fails the init. |
| `turn-limit` | the model routes to Gemini or OpenCode | writes the recipe's `max_turns` into the CLI's settings file (see [Turn limits](../reference/crd-agentdefinition.md#turn-limits)). A Gemini run without `max_turns` writes `-1`, so a continued conversation does not bring back the previous run's cap. |

**Gemini request timeout.** gemini-cli gives each request 60 seconds to start answering, and a thinking model on a large
context can take longer; the request then fails with `fetch failed` and the CLI resends the same
context after a backoff. The one setting that changes that limit is an experiment flag
(`DEFAULT_REQUEST_TIMEOUT`, in seconds), which the CLI reads from a local file when `GEMINI_EXP`
names one. So the `mcp` init tool writes `/agent/.gemini/experiments.json` with that flag at 600 s,
and the Gemini agent container gets `GEMINI_EXP` pointing at it. To use your own file or value,
set `GEMINI_EXP` in the definition's `resources.env`; that entry replaces the default.

**Gemini under `bypass`.** `--yolo` alone does not grant every tool: gemini-cli's built-in rules
still decide whatever yolo does not cover. A headless run denies every shell command whenever the
approval mode is not yolo, and plan mode, which the model can enter by itself, denies everything.
The call then fails with `Tool execution denied by policy.`. So the `mcp` init tool also writes
`/agent/.gemini/bypass-policy.toml`, a policy that allows every tool in every approval mode
(pipes and redirections included) and denies only `ask_user`, since nobody answers a headless run.
A `bypass` run's command loads it with `--policy`, at user tier, above every built-in rule. `--policy`
replaces the user policies directory, so the command names `/agent/.gemini/policies` too: a hook
bundle can still ship its own policy files there, and a deny rule in one still applies. An `auto` run
loads neither, and the CLI's own rules apply.

A repo's `token_secret` names the **environment variable** holding its access token (the controller
populates it from the secret store, the same way [secrets](./agentdefinition.md) become env
vars). The clone authenticates through a git credential helper that reads that variable **by name**
at clone time, so the token value never appears in an argv or a log line. The env-var name is
validated before use, and the repo url is never passed through a shell.

The first repo's token is also offered as `GH_TOKEN` and `GH_ENTERPRISE_TOKEN`, so the `gh` CLI is authenticated
on github.com and on a GitHub Enterprise Server host alike. A recipe that sets `GH_ENTERPRISE_TOKEN` itself keeps its own value.

The helper persisted into the clone's config additionally falls back to a token **file** at
`<clone>/.git/agent-token` (written by the init, `0600` before a byte lands) when the variable is
unset or empty: some agent CLIs spawn their shell-tool children with a scrubbed environment, in
which the env-only helper answered an empty password and every push died on "terminal prompts
disabled" with the round complete. The environment stays the primary path; the file lives inside
`.git/` so it can never be committed, and is removed with the clone.

For an https origin the token is persisted a third way, as an `http.<origin>.extraheader`
(`AUTHORIZATION: basic base64(x-access-token:<token>)`, the mechanism `actions/checkout` uses),
scoped to the clone's own scheme and host, so a remote on any other host never receives it. The
Gemini CLI runs every shell command with `GIT_CONFIG_*` environment entries that empty
`credential.helper` (and point global and system config at `/dev/null`). Environment config
outranks the repo's, so the helper above is wiped before git ever asks it, and the token file
cannot help. Gemini overrides nothing under `http.*` and repo-local config still loads, so the
header authenticates the push anyway. Git sends the header on every request to that origin, so it
is what authenticates for every vendor; the helper keeps answering for an origin that gets no
header. The header lives in `<clone>/.git/agent-auth.gitconfig` (`0600`), which the clone's config
pulls in with `include.path`; the shell builds it from the variable's value, so the token is never
in an argv, and `.git/config` itself still only names where the secret lives. An unset variable
writes no header.

**A git-credential broker replaces the launch-time token when the run has one.** An Agent whose
`parameters` carry `git_credential` (a run credential) and `git_credential_url` (the broker)
gets them as `AGENT_GIT_CREDENTIAL` and `AGENT_GIT_CREDENTIAL_URL` — controller-owned names a
recipe cannot override. The clone's credential helper then POSTs `{"repo":"<owner>/<name>"}` to
the broker under `Authorization: Bearer $AGENT_GIT_CREDENTIAL` and answers git with the
`username`/`password` it returns, so the token is minted at the moment git authenticates, scoped
to that one repo, and never outlives the run. The same helper is persisted into the clone's config,
so a push hours later asks again rather than presenting a token that has since expired. Only the
variable names and the repo's `owner/name` are in the helper script; a repo whose `owner/name`
holds anything but GitHub's name characters is not spliced in at all, and clones the way it would
without a broker. The broker is expected to verify the run credential and grant only the repo it
names, only while its run is open.

**None of that push auth exists when the recipe sets
[`delivery.pullRequest`](../tasks/open-pull-requests.md).** The init still clones with the token,
but persists no helper, token file or header into the clone, and the agent container gets neither the
repo's token variable nor `GH_TOKEN` nor `GH_ENTERPRISE_TOKEN` nor the broker variables. A `courier` container pushes the work
instead.

Before running the tools it **self-bootstraps prerequisites**: any executable a tool needs (`git`,
`bash`, `curl`, `sha256sum`, `base64`) that isn't on `PATH` is installed using the package manager detected
from the distro (`apt`/`dnf`/`apk`); `curl` is installed together with `ca-certificates`, so its
https downloads verify on a bare base image too. The staging tools add `sh`, `curl`, and `tar` when they are
active. On a base image that already ships these, nothing is installed.

Throughout, the init reports its own lifecycle (`started`, per-tool `running`, `succeeded`,
`failed`) to the **same `output.sinks`** as the agent (`AGENT_SINKS` + `AGENT_NOTIFY_URL`), using the
same `{"source": {…}, "event": …}` envelope, so init progress is observable on the same channel and
correlates with the agent's events. A non-zero exit fails the Pod before the supervisor starts.

Adding a tool is one new `Tool` implementation plus a registry entry; adding a distro is one new
`PackageManager`; nothing else changes.

## The supervisor

The supervisor is the Pod's entrypoint (PID 1). It:

- Spawns the agent argv it was handed (built by the controller from the recipe).
- Reads the agent's stdout line by line, **wraps each event in a `{"source": {…}, "event": …}`
  envelope** stamped with the run's identity (agent, station, task, pod, namespace) so it stays
  traceable through a workflow, echoes the enriched event to its own stdout (captured in the pod
  logs, and therefore in `status.output`), and **fans it out to every configured sink**: `http`
  (POST) and `file` (append).
- Captures the agent's **stderr** and forwards it to the pod log tagged `[agent]`, rather than
  letting it inherit the supervisor's. It is where a CLI prints auth failures, rate limits and stack
  traces; inherited raw it interleaved with the JSONL event stream the controller caps into
  `status.output`, where a consumer could not tell a crash trace from a malformed event.
- Reads back any file the recipe declared under [`output.watch`](../reference/crd-agentdefinition.md)
  once the agent exits, raising each as a named `{"kind": "file"}` event on the same sinks — *before*
  the terminal lifecycle event, so a consumer treating that as end-of-stream still receives it. A
  watch with `upload` has its bytes POSTed to the upload URL instead, and its event carries the
  size and SHA-256 rather than the content. See the [Notification API](../reference/notification-api.md).
- Enforces its **own run deadline** (`AGENT_DEADLINE_MS`, injected by the controller a fixed margin
  inside the Job's `activeDeadlineSeconds`). An agent that neither exits nor emits a terminal event
  would otherwise leave the supervisor waiting until the kubelet killed the pod — taking the terminal
  event with it, so a wedged run simply stopped. Instead the supervisor forces the agent down
  (`SIGTERM`, then `SIGKILL`), still reports, and exits `124`.
- Forwards `SIGTERM`/`SIGINT` to the agent for graceful shutdown, and ignores `SIGPIPE` so a broken
  sink can't kill it.
- Exits with the agent's exit code.
- Starts the agent once more, without the resume, when its CLI could not continue the conversation
  the run was handed. See [continuing a conversation](#continuing-a-conversation).
- Archives this run's conversation state and POSTs it back when the recipe set
  `resources.conversation.pin`, so a later run can continue it. Best-effort: a failed save costs the
  *next* run its continuity, never this one its result.

It runs on vibe's event loop and uses vibe's HTTP client for http sinks.

### Realtime mode

For a [realtime session](../tasks/realtime-sessions.md) the controller sets `AGENT_REALTIME_STYLE`,
and the supervisor runs a session instead of a single run:

- It serves `POST /v1/prompt` and `POST /v1/close` on port 8090. It accepts only the run's token
  (`AGENT_REALTIME_TOKEN`), which it removes from its environment before starting the agent, so the
  agent cannot prompt its own session.
- It runs prompts one turn at a time, in arrival order, starting with `AGENT_REALTIME_PROMPT` when it is
  set. With style `stdin` (Claude) one long-lived process gets each prompt as a `stream-json` line on
  stdin, and each `result` ends a turn. With style `turn` each prompt spawns its own process, and once
  a session id is known the supervisor uses `AGENT_REALTIME_NEXT_ARGV`, which resumes it.
- It raises a [turn event](../reference/notification-api.md#turn-events) when a turn starts and ends,
  and a [session event](../reference/notification-api.md#session-events) when the session id is known.
- It ends the session on a close (once queued turns ran), after `AGENT_REALTIME_IDLE_MS` with no turn,
  or on `SIGTERM`, which in this mode it handles itself instead of forwarding. It then saves the
  conversation under the session id (when the definition sets `resources.conversation.source` and the
  vendor keeps state) and exits 0. The run deadline still applies and exits `124`, and a Claude CLI that
  exits by itself ends the session with the CLI's own exit code.

## Pluggable agents

The agent CLI is **not hardcoded**. `agentcore.agent.Agent` is a small interface (`name()` and
`command(recipe, renderedPrompt)`) that each provider implements, mapping the
[`AgentDefinition`](./agentdefinition.md) recipe (model, tools, permission mode, max turns) to
the provider's argv. The controller's job-builder picks the adapter from the recipe's `model` and
bakes the resulting command into the Job; the supervisor just runs it.

| Provider | Models | Adapter | Command |
| --- | --- | --- | --- |
| Claude Code | `claude-*`, and anything unrecognized (the default) | `ClaudeAgent` | `claude --print --output-format stream-json …` |
| OpenAI Codex | `gpt-*`, `o1*`/`o3*`/`o4*`, `*codex*` | `CodexAgent` | `codex exec --json …` |
| Google Gemini | `gemini-*` | `GeminiAgent` | `gemini --prompt … --output-format stream-json` |
| OpenCode | any id containing `opencode`, e.g. `opencode/anthropic/claude-sonnet-4-6` | `OpenCodeAgent` | `opencode run --format json …` |
| Pi | `pi`, and ids starting `pi/`, e.g. `pi/anthropic/claude-sonnet-4-6` | `PiAgent` | `pi --mode json --approve --model <provider>/<model> … -- <prompt>` |
| Command runner | the literal id `exec` | `ExecAgent` | the argv from the recipe's `tool_config.command`, with the rendered prompt appended |

Routing is checked in that order, so `opencode/openai/gpt-4.1` reaches OpenCode rather than matching
the Codex `gpt` rule. Pi is matched by an exact prefix, ahead of the other rules: `pi/openai/gpt-5`
reaches Pi, while `gpt-pilot` stays with Codex and `claude-pi` with Claude Code. A bare `pi` runs
Pi's own default model; `pi/<provider>/<model>` passes `<provider>/<model>` to `--model`. The `exec` adapter is the non-LLM escape hatch: it spawns a deterministic
command that must honour the same NDJSON stdout protocol (ending with a `{"type":"result", …}` line),
so a scripted step runs on the same rails as a model.

They all emit newline-delimited JSON, so the supervisor streams them identically. Adding a provider
is one new `Agent` implementation plus a `model` match; nothing else changes.

Because the adapter owns the argv, tool permissions map differently per vendor: OpenCode governs tool
access through its own permission model, so a recipe's `allowed_tools` / `disallowed_tools` do not
become flags there.

Pi takes the lists as `--tools` and `--exclude-tools`, comma-joined. Its tool names are lower-case
(`read`, `bash`, `edit`, `write`), and `--exclude-tools` applies to MCP tools too. Pi never asks for
approval, so `permission_mode` has nothing to map to: every Pi run behaves like `bypass`.
`--approve` trusts the checked-out project's Pi config, which a headless run cannot be asked about;
the pod is the trust boundary, as with Gemini's `--skip-trust`. Pi has no turn limit, so the
Station's deadline is the only cap. The adapter sets `PI_OFFLINE=1`, which stops Pi's start-up
calls to pi.dev (version check and model-catalog refresh).

## Continuing a conversation

By default every run is a fresh conversation. `resources.conversation` makes a run continue a
previous one: `{source, id}` points at the archive of the earlier run's state, the init restores it
into the vendor's own state directory under `$HOME`, and the adapter resumes it.

The seam is vendor-neutral because the CLIs disagree on both halves. Claude appends `--resume <id>`
before the `--` prompt terminator; Codex makes `resume` a *subcommand* taking the prompt as a
positional (`codex exec resume <id> <prompt>`). Claude stores state at
`.claude/projects/<cwd-slug>/<id>.jsonl` while Codex uses
`.codex/sessions/<YYYY>/<MM>/<DD>/rollout-<timestamp>-<id>.jsonl` — a path that cannot be derived
from the id. So state is addressed as a **directory** (`Agent.stateDir()`) and moved as an archive,
which handles multi-file formats for free.

| Provider | State directory | Can pin a chosen id |
| --- | --- | --- |
| Claude Code | `.claude/projects` | yes (`--session-id`) |
| OpenAI Codex | `.codex/sessions` | no — the CLI assigns its own id |
| Google Gemini | `.gemini` | no — the CLI assigns its own id |
| Pi | `.pi/agent/sessions` | yes (`--session-id`) |
| OpenCode, `exec` | — | no |

Pi resumes with `--session <id>`. A run that both resumes and pins an id passes `--fork <id>
--session-id <pin>` instead, since Pi refuses `--session` together with `--session-id`. The state
directory holds only transcripts, so a restored conversation never brings back `mcp.json`,
`models.json`, settings or credentials.

Gemini resumes by position rather than by id: gemini-cli only accepts a session id it issued
itself, and it has no pin flag to make the caller's id one, so `--resume <caller id>` exited
`FATAL_INPUT_ERROR` (42) before the first turn. The adapter passes `--resume latest` instead. That
is exact here because the restored archive holds only the conversation being continued, and when
nothing was restored `latest` starts a fresh session with a warning — which keeps the restore
best-effort rather than turning a missing archive into a failed run.

`pin` is the id this run saves its *own* state as, which makes each run a **fork**: the run it
continued is left intact and independently resumable, so a caller can go back to an earlier run
rather than only ever the latest. A vendor whose CLI cannot accept a chosen id reports that by
returning no arguments rather than appearing to support it.

Everything on this path is best-effort. A missing or unreachable archive leaves the run with a fresh
conversation, and a failed save costs the *next* run its continuity — never this one its result.

The same holds for state the CLI cannot resume. Nothing records which vendor's CLI wrote an archive,
so a run whose model was changed to another vendor's restores state its CLI does not read: a Claude
run handed a Gemini archive finds no session under `.claude/projects`, and `claude --resume <id>`
exits `1` with `No conversation found with session ID` before its first turn. A transcript the CLI
cannot parse, or an archive that was never saved, ends the same way. The supervisor therefore holds
back the output of an agent that was asked to resume until the CLI announces a session. When the
agent instead exits non-zero without one, the supervisor:

- writes what the agent printed to the pod log, prefixed `[conversation]`, and keeps it off stdout
  and the sinks, so a consumer does not take the refusal for the run's result;
- raises one `agent`/`running` lifecycle event with `tool: "conversation"` and
  `reason: "resume-failed"`;
- runs the agent again with the argv of a run that continues nothing (`Agent.freshCommand`), under
  the same `pin`, within what is left of the run deadline.

The agent then works from its prompt alone: the earlier turns are lost to it, and the conversation
the run saves starts at this run. A run that was resumed and fails later is not run again, and
neither is a run that received `SIGTERM` or `SIGINT`. Only batch runs do this; a
[realtime session](../tasks/realtime-sessions.md) resuming a session its CLI refuses still fails.

## Fallback model

A recipe can name a second model for the case where the first one fails the run:

```yaml
spec:
  model: claude-sonnet-4-6
  modelFallback: gemini-3.1-flash-lite
```

`modelFallback` is optional, on the AgentDefinition and, for one run, on the Agent, whose value
wins. When the run's Job fails because the agent CLI failed, the controller starts a second Job for
the same Agent with `modelFallback` in place of `model`. The Agent stays `Running` and
`status.modelFallback` becomes `true`.

The agent CLI failed when the `agent` container ended with an exit code from 1 to 127 other than
124. Some CLIs exit with a higher code of their own: gemini-cli exits with the HTTP status of the
refused model call, so a `429` ends as 173 and a `503` as 247. The supervisor reports such an exit
as 1, so it counts as the CLI failing too. Pi does the opposite: with `--mode json` it exits 0 even
when the model call failed, and says so only in its last event, `agent_end`, whose last assistant
message stops with `error`, `aborted` or `length`. The supervisor reads that event, so an exit 0
after a stop event that reports a failure counts as exit 1 for every vendor. These failures do not
start the second run:

| The run failed because | What the controller sees |
| --- | --- |
| the run deadline passed | exit code 124 from the supervisor, or the Job's `DeadlineExceeded` |
| the pod was evicted, drained, cancelled or out of memory | an exit code of 128 or more, or no pod to read |
| the init container failed | the `agent` container never ran |
| the pull request delivery failed | the agent itself exited 0 |
| the recipe cannot run | the Agent is `Failed` before any Job is created |

The second run is an ordinary run:

- It is a new Job named `agent-job-<agent>-fallback`, with a new pod: the init container clones the
  repos again and installs the CLI of the vendor the fallback model routes to. Nothing the first run
  wrote to its workspace is carried over.
- The Station's `deadlineMinutes` applies to it from when it is created.
- The Agent already holds its Station slot, so the second Job does not wait for one.
- A fallback on another vendor needs that vendor's credentials, like any run on that model.
- It happens once. If the second run fails, the Agent is `Failed` with the second run's
  `exitCode`, `output` and `failureReason`.

The first Job and its pod log stay until the Job's time-to-live removes them, so the first failure
can still be read there. Sinks receive the first run's events, ending in `agent`/`failed`, and
then the second run's events for the same Agent.

A fallback that could never run fails the Agent up front, with the reason in
`status.failureReason`: `modelFallback` is refused with `execution: realtime`, where a live session
is not run twice, and when the fallback model's vendor does not support the recipe's
`mcp_servers`. For `execution: batch`, `modelFallback` applies to the CLI Job a timed-out batch
falls back to, never to the batch request.

## Skills

`resources.skills` names the skills a run gets and `resources.skills_source` is the registry base URL
they come from. The init's skills tool stages three things into `$HOME/.claude` (`HOME` is `/agent`,
which is where headless `claude --print` auto-loads user scope — project scope under cwd `/` never
fires): the cloned repo's own `.claude/skills`, the registry's `settings.json`, and each named skill
fetched as `<source>/<name>.tar.gz`.

Every vendor gets the skills. Gemini CLI and Codex do not read `$HOME/.claude/skills`; they discover
user skills in `$HOME/.agents/skills/<name>/SKILL.md`, which Claude Code ignores. So the tool finishes
by copying `$HOME/.claude/skills` into `$HOME/.agents/skills` (a copy, because Codex skips symlinks),
with or without a registry, so a repo's own skills reach those CLIs too.

Each skill fetch sends the run's model in an `X-Agent-Model` header (read from `$AGENT_MODEL` at run
time, empty when the run names no model). A registry may use it to tailor a skill to the model that
will read it; one that ignores the header serves every model the same tarball.

A recipe that sets `resources.skills_source_authorization_secret` names an `agent-secrets` key, and each
skill fetch then also sends that key's value as its `Authorization` header. A registry can use it to
serve one caller a version of a skill another caller does not get. The value is given to the init
container alone, as `AGENT_SKILLS_AUTHORIZATION`, and reaches `curl` on stdin; the agent container never
holds it. The `settings.json` and hook bundle fetches do not send it.

Skills are **fetched, never baked**. Nothing org-specific lives in the agent image, so the subsystem
stays consumer-agnostic: the recipe declares intent and hands over a URL, and the subsystem knows
nothing of the registry beyond it. The URL is read from `$AGENT_SKILLS_SOURCE` at run time so a
recipe-supplied string never enters a shell command, and skill names are validated against injection
before use.

## Hooks

A hook is how an org puts a guard between the agent and its tools — refuse a command, audit a call —
and every CLI reads hooks in its own format from its own place under `$HOME`: Claude Code from
`.claude/settings.json` (also passed as `--settings`), Codex from `.codex/`, Gemini from
`.gemini/settings.json`, OpenCode from its plugin directory, Pi from `.pi/agent`. The subsystem
translates none of those.
Instead the registry publishes **one bundle per vendor** at `<skills_source>/hooks/<vendor>.tar.gz`,
laid out relative to `$HOME` in that vendor's native format, and the init's hooks tool extracts it
there for whichever vendor the run's `model` routes to — the same routing that picks the CLI to
install and the adapter to run. A Claude bundle therefore carries `.claude/settings.json` plus
whatever scripts its hook commands name; a Codex bundle carries `.codex/…`. Adding a vendor to the
registry is adding a directory; the subsystem does not change.

The vendor name comes from the adapter, never from recipe input, and the URL is the same
`$AGENT_SKILLS_SOURCE` env reference skills use. The tool runs after `skills`, so a Claude bundle's
`settings.json` wins over the flat `<source>/settings.json` the skills tool stages (kept for
registries that predate bundles). Like skills it is best-effort: a registry with no bundle for this
vendor leaves the run without org hooks and never fails it.

The bundle is extracted at the root of `$HOME`, not under `.claude`, so whoever controls the
`skills_source` a recipe names can place any dotfile the run's CLI or tools will read. That is the
same trust the skills tool already extends to the source (a recipe is org-authored), and `tar`
strips leading slashes and refuses `..` members, so a bundle cannot write outside `$HOME`.

## Output and credentials

- **Output** is emitted as one self-identifying JSON event per line:
  `{"source": {"agent","station","task","pod","namespace"}, "event": <the agent's JSON>}`, so any
  consumer in a workflow / assembly line can correlate it back to its run. It always goes to stdout
  (pod logs), which the controller reads back on a terminal transition into the Agent's
  `status.output` (alongside the agent container's real `status.exitCode`), capped to the last
  `MAX_OUTPUT_BYTES` (default 256 KiB, tail-preserving) so the Agent object stays under etcd's
  ~1.5 MB per-object limit. If the pod was already garbage-collected by the time the controller reads
  back, the Agent still reaches a terminal phase but `status.failureReason` records why the output is
  missing (see the [controller lifecycle](./controller-lifecycle.md)) rather than leaving it
  silently empty. It also goes to every sink
  the recipe declares: `http` (POST per event) and `file` (append per event). When `output.select` is
  set, sink delivery is filtered to the listed event types; each provider event is normalized to the
  `tool_call`/`message`/`tool_result`/`result`/`usage` vocabulary and matched against the selectors
  (with optional `tool`/`contains` narrowing); stdout still receives every event type, so
  `status.output` is never `select`-filtered, only size-capped to the tail.
- **Credentials** are the agent's own concern: the controller injects the provider's API key
  (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, …) as an environment variable from a Kubernetes Secret
  (`AgentDefinition.spec.resources.secrets`). Each `secrets` entry `{name, ref}` becomes a container
  env var `name` sourced via `secretKeyRef` from a single namespace Secret named **`agent-secrets`**,
  with `ref` as the key inside it (the operator creates that Secret out of band). An entry that
  sets `secret` reads its key from that Secret of the same namespace instead; its name must start
  with `agent-secrets-`, which lets a host keep one Secret per repository and name it on each run's
  Agent. Plain
  `resources.env` entries are injected as literal env vars. The supervisor inherits this environment
  and passes it to the agent CLI; it stages nothing itself.

  **Codex keys.** `codex exec` reads its key only from `CODEX_API_KEY` and ignores
  `OPENAI_API_KEY`. Either name works in `resources.secrets` or `resources.env`: for a Codex run
  with an `OPENAI_API_KEY` entry and no `CODEX_API_KEY` of its own (in `secrets` or `env`), the
  controller also injects `CODEX_API_KEY` with whatever `OPENAI_API_KEY` resolves to in the pod. A
  secret becomes a second `secretKeyRef` to the same `agent-secrets` key, so the key still never
  reaches argv or disk; a literal `env` value is copied as is. Other vendors are unaffected.

  **Microsoft Foundry.** Entries in `agent-secrets` can point Claude Code and Codex runs at
  Foundry. The controller offers `AGENT_PROVIDER` and each harness's Foundry entries as optional
  references, and the pod acts on them. For these two vendors the vendor key (`ANTHROPIC_API_KEY`,
  `OPENAI_API_KEY`) is also an optional reference. A missing one no longer blocks the pod from
  starting. The run starts and the CLI reports the authentication error. See
  [Run on Microsoft Foundry](../tasks/run-on-foundry.md).

  **Batch exception.** For a definition with `execution: batch` there is no run pod: the controller
  itself reads the key that a `resources.secrets` entry points at from `agent-secrets` and sends it
  to the vendor's batch API. The entry's name depends on the vendor the model routes to:
  `ANTHROPIC_API_KEY` for Claude, `GEMINI_API_KEY` for Gemini and `OPENAI_API_KEY` for Codex. This is the one case where a provider key
  leaves the run pod's environment, and it needs the opt-in `components/batch` kustomize component;
  see [RBAC & network](../reference/rbac-and-network.md#batch-component-opt-in).

## Batch execution path

A definition with `execution: batch` skips everything above. No Job, init container or supervisor
runs. The controller renders the prompt from the Agent's `parameters`, submits it as a one-request
batch to the batch API of the model's vendor (the request's custom id is the Agent's uid), and polls
it from its reconcile loop:

| Vendor | Batch API | Lines written to `status.output` |
| --- | --- | --- |
| Claude | Anthropic Message Batches | Claude `stream-json`: `system` init, `assistant` with the `text` blocks only, then `result` with `usage`, the batch-discounted `total_cost_usd` and `session_id` |
| Gemini | Gemini Batch API | Gemini `stream-json`: `init`, the assistant's text as one `message`, then `result` with `stats` |
| Codex | OpenAI Batch API | Codex `exec --json`: `thread.started`, `turn.started`, the text as one `agent_message` item, then `turn.completed` with the usage |

These are the lines the vendor's CLI prints for a single-turn, no-tool run, so a parser that reads a
CLI run's output reads a batch run's output the same way.

Because it is a single model call, a batch run has no tools, turns, repositories, MCP servers, skills,
conversation resume, watched files or per-run input files;
definitions (or Agents, for `files`) that set them are rejected. The controller also delivers the
lines, through `output.select`, to the definition's `output.sinks`, followed by the run's terminal
lifecycle event. If the batch times out with `onTimeout: fallback`, the
controller starts an ordinary Job for the same definition, and the rest of this page applies to it.
See [batch runs](../tasks/batch-runs.md).
