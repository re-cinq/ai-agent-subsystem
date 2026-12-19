---
title: AgentDefinition CRD
description: Full field reference for the AgentDefinition custom resource.
---

**Group/Version:** `agents.re-cinq.com/v1beta1` · **Kind:** `AgentDefinition` · **Scope:**
Namespaced · **Short names:** `agentdef`, `ad`

The recipe. It has a `spec` and no `status`.

## `spec`

| Field | Type | Default | Notes |
| --- | --- | --- | --- |
| `description` | string |  | Human summary for operators. |
| `model` | string | runtime default | Model id, e.g. `claude-sonnet-4-6`. Selects the tool adapter. The [ModelCatalog](./crd-modelcatalog.md) lists the ids the configured keys can run; the value is not checked against it. |
| `modelFallback` | string | none | Model id the run restarts on, once, when the agent CLI fails on `model`. Any vendor; not checked against the ModelCatalog. Refused with `execution: realtime`, and when its vendor cannot run the recipe's `mcp_servers`: either fails the Agent with the reason instead of starting a Job. See [Fallback model](../concepts/agent-runtime.md#fallback-model). |
| `prompt` | string |  | Task template; `{placeholder}` tokens filled from Agent `parameters`. |
| `allowed_tools` | []string |  | Permission rules, e.g. `Bash(npm run test:*)`. |
| `disallowed_tools` | []string |  | Scoped denials, e.g. `Bash(rm *)`. |
| `permission_mode` | enum | `auto` | `auto` enforces allow/deny lists; `bypass` grants all. |
| `max_turns` | int |  | Agentic turn cap; omit for uncapped. Not for Codex or Pi: see [Turn limits](#turn-limits). |
| `execution` | enum | `interactive` | `interactive` runs the CLI in a Job pod. `batch` sends the prompt to the vendor's batch API from the controller; see [batch runs](../tasks/batch-runs.md). `realtime` keeps the CLI running in its Job pod and feeds it prompts over HTTP until it idles out or is closed; see [realtime sessions](../tasks/realtime-sessions.md). |
| `batch` | object |  | Batch settings, read only when `execution: batch`; see below. |
| `realtime` | object |  | Realtime settings, read only when `execution: realtime`; see below. |
| `resources` | object |  | Run inputs; see below. |
| `output` | object |  | Result contract; see below. |
| `delivery` | object |  | What happens to the run's work once the agent exits; see below. |
| `tool_config` | object |  | Raw passthrough for tool-specific knobs; unknown fields preserved. |

### `spec.resources`

| Field | Type | Notes |
| --- | --- | --- |
| `env` | [] `{name, value}` | Plain environment variables. |
| `secrets` | [] `{name, ref, secret?}` | `name` is the env var; `ref` is an allowlisted secret-store key. `secret` names the Secret that holds the key: `agent-secrets` when left out, or a Secret named `agent-secrets-<suffix>` in the same namespace, such as one per repository. Any other name fails the Agent. A Codex run accepts its key as `OPENAI_API_KEY` or `CODEX_API_KEY`, here or in `env`; see [Credentials](../concepts/agent-runtime.md). |
| `mcp_servers` | [] object | `{name, transport(stdio\|http\|sse), command?, args?, url?, headers?: [{name, ref}], env?: [{name, ref}], headers_secret?}`. `headers` (http/sse) and `env` (stdio) take their values from `agent-secrets` keys; `headers_secret` is the deprecated single-`Authorization` form. See [Connect MCP servers](../tasks/connect-mcp-servers.md). Names must be unique; `http`/`sse` need `url`, `stdio` needs `command`; header and env names must be valid and unique. Not supported by the `exec` model; Codex does not support `sse`. A violation fails the Agent with the reason instead of starting a Job. |
| `repos` | [] object | `{name, url, ref?, path?, token_secret?}`. |
| `skills` | []string | Skill names staged into the run's `$HOME/.claude/skills` (and copied to `$HOME/.agents/skills` for Gemini CLI and Codex), fetched from `skills_source` as `<source>/<name>.tar.gz` with an `X-Agent-Model` header carrying the run's model. The recipe declares intent; each adapter realizes it. |
| `skills_source` | string | Base URL of the skill/settings registry. The init also fetches `<source>/settings.json` (Claude's flat session settings) and `<source>/hooks/<vendor>.tar.gz` — the hook bundle for the vendor the `model` routes to, in that vendor's native format, extracted relative to `$HOME`. Empty means no fetch — the cloned repo's own `.claude/skills` is still staged and copied. |
| `skills_source_authorization_secret` | string | An `agent-secrets` key whose value the init sends as the `Authorization` header of each `<source>/<name>.tar.gz` download, for a registry that serves each caller its own version of a skill. Only the init container gets it (as `AGENT_SKILLS_AUTHORIZATION`); the agent container does not. Empty means the downloads carry no credential. The settings and hook bundle fetches never send it. |
| `conversation` | object | `{source, id?, pin?, headers_secret?}` — a previous run this one continues. The init restores its state before the agent starts; the supervisor saves this run's own state as `pin`. `id` is opaque to the subsystem. |

### Turn limits

`max_turns` reaches each CLI through its own setting:

| CLI | How the cap is applied | At the cap |
| --- | --- | --- |
| Claude | `--max-turns` | the run fails |
| Gemini | `model.maxSessionTurns` in `/agent/.gemini/settings.json` | the run fails |
| OpenCode | `agent.build.steps` in `/agent/.config/opencode/opencode.json` | the last turn answers without tools, and the run can still succeed |
| Codex, Pi | not possible, the CLI has no turn limit | the Agent fails before any Job starts |
| `exec` | ignored, a command has no turns | |

For Codex and Pi the Agent's `failureReason` is `codex has no turn limit, so max_turns cannot be
applied` (or `pi has ...`). The same check runs for a `modelFallback`, prefixed `modelFallback: `.
Leave `max_turns` out of such a definition and bound the run with the Station's `deadlineMinutes`.

### Pi models

A `model` of `pi` or `pi/<provider>/<model>` runs the [Pi](https://pi.dev) coding agent, for example
`pi/anthropic/claude-sonnet-4-6` or `pi/openrouter/qwen/qwen3-coder`. A bare `pi` uses Pi's own
default model. See [pluggable agents](../concepts/agent-runtime.md#pluggable-agents) for how the
id reaches the CLI.

A Pi definition must map the key of its provider in `resources.secrets` (or set it in
`resources.env`). The key reaches the run only as an environment variable from a secret reference:
the subsystem never passes it as `--api-key` and never writes Pi's `auth.json`. A definition
without the key fails the Agent before any Job starts with
`pi model <model> needs a resources.secrets entry named <name>`, for example
`pi model pi/anthropic/claude-sonnet-4-6 needs a resources.secrets entry named ANTHROPIC_API_KEY`.
The same check runs for a Pi `modelFallback`, prefixed `modelFallback: `.

| Provider in the model id | Accepted names, first one in the message |
| --- | --- |
| `anthropic` | `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN`, `ANTHROPIC_OAUTH_TOKEN`; on Foundry `ANTHROPIC_FOUNDRY_API_KEY` |
| `openai` | `OPENAI_API_KEY`; on Foundry `AZURE_OPENAI_API_KEY` |
| `azure` | `AZURE_OPENAI_API_KEY` |
| `google` | `GEMINI_API_KEY` |
| `openrouter` | `OPENROUTER_API_KEY` |
| `mistral`, `groq`, `xai`, `deepseek`, `together`, `fireworks` | `MISTRAL_API_KEY`, `GROQ_API_KEY`, `XAI_API_KEY`, `DEEPSEEK_API_KEY`, `TOGETHER_API_KEY`, `FIREWORKS_API_KEY` |

The other providers follow Pi's own list of key variables, which
[`vendors/pi/credentials.d`](https://github.com/re-cinq/ai-agent-subsystem/blob/main/packages/agentcore/source/agentcore/vendors/pi/credentials.d)
copies. A provider that signs in another way is not checked: `google-vertex` (application default
credentials), `amazon-bedrock` (AWS credentials, which the definition maps itself), and a bare `pi`.
For those a missing credential shows up as a failed run.

Pi runs follow the cluster's [Microsoft Foundry switch](../tasks/run-on-foundry.md#pi). Batch
execution does not accept pi models.

### `spec.batch`

| Field | Type | Default | Notes |
| --- | --- | --- | --- |
| `timeoutMinutes` | int (min 1) | `1440` | Minutes to wait for the batch result, counted from the Agent's `startedAt`. |
| `onTimeout` | enum | `fail` | `fail` cancels the batch and marks the Agent `Failed` with reason `batch timed out`. `fallback` cancels the batch and runs the same definition as an ordinary CLI Job, which is faster but costs full price. |
| `maxTokens` | int (min 1) | `16000` | The batch request's `max_tokens`. Models that always think spend part of it on thinking. |

#### Batch validation

A batch request is one model call with no tool loop, so a definition with `execution: batch` may only
set the fields a single call can use. The controller checks this when it reconciles an Agent, and
fails the Agent with `batch execution does not support <field>` when the definition sets any of:

- `allowed_tools`, `disallowed_tools` or `max_turns`
- `resources.repos`, `resources.mcp_servers`, `resources.skills` or `resources.conversation`
- `output.watch`
- the `exec` model
- an opencode or pi model, rejected with `batch execution does not support opencode models` or
  `batch execution does not support pi models`. Claude, Gemini and Codex-routed (OpenAI) models are
  accepted.

`output.schema` is allowed: it is sent as the request's structured-output format
(`output_config.format` of type `json_schema` for Claude, `generationConfig.responseJsonSchema` with
`responseMimeType: application/json` for Gemini, `text.format` of type `json_schema` with
`strict: true` for OpenAI). An empty `model` (on the definition and the Agent) sends
`claude-opus-5-5`; a Gemini or OpenAI model is always named, so it is sent as given. A controller without the batch component fails every batch Agent with
`batch execution is disabled on this controller`; see
[enabling batch](../tasks/batch-runs.md#enable-batch-on-the-controller).

The model checked is the run's model: an Agent's `spec.model` overrides the definition's, as for a
Job, so an Agent that overrides a batch recipe with an opencode or pi model fails with the same
reason. An Agent that sets `spec.files` on a batch recipe fails with
`batch execution does not support files`, since there is no workspace to download them into.

The definition must also map the vendor's API key: a `resources.secrets` entry named
`ANTHROPIC_API_KEY` for a Claude model, `GEMINI_API_KEY` for a Gemini model, or `OPENAI_API_KEY`
for a Codex-routed model. Without it the
Agent fails with `batch execution needs a resources.secrets entry named <name>`, for example
`batch execution needs a resources.secrets entry named GEMINI_API_KEY`.

### `spec.realtime`

| Field | Type | Default | Notes |
| --- | --- | --- | --- |
| `idleTimeoutMinutes` | int (min 1) | `15` | Minutes without a prompt or a running turn after which the session ends and the Agent goes `Succeeded`. The conversation is saved when `resources.conversation.source` is set and the vendor keeps state. The Station's `deadlineMinutes` stays the hard limit. |

A realtime run saves its conversation under its own session id and resumes the one its Agent names in
`spec.resumeSession`, so a definition with `execution: realtime` must leave `resources.conversation.id`
and `resources.conversation.pin` empty; set only `source` (and `headers_secret`). A controller without
both `REALTIME_API_TOKEN` and `REALTIME_SIGNING_KEY` (the `deploy/components/realtime` component) fails every realtime Agent with `realtime execution is disabled on this controller`.

### `spec.output`

| Field | Type | Notes |
| --- | --- | --- |
| `format` | enum | `text`, `json`, or `stream-json`. |
| `schema` | JSON Schema | Optional validation of the result. |
| `select` | [] object | Event filters: `{event(tool_call\|message\|tool_result\|result\|usage), tool?, role?, contains?}`. |
| `sinks` | [] object | `{type(stdout\|http\|file), url?, headers_secret?, path?}`. |
| `watch` | [] object | `{event, path, upload?}` — files the run is expected to produce; each is raised as a named `kind:"file"` event once the agent exits. Relative paths resolve against `WORKSPACE_DIR`. Inline content is capped at 128 KiB; set `upload` to deliver larger files by reference. |

#### `spec.output.watch[].upload`

Without `upload`, the file's contents ride the event (`content`). With it, the supervisor POSTs the
file's bytes to a URL and the event carries only its size and digest — for artifacts past the inline
cap, or that should never pass through the event stream and `status.output`.

Every upload also carries `X-Agent-Exit-Code`, the agent's exit code: the file is read after the
agent exits, whatever the outcome, so a receiver can tell a failed run's file from a result.

| Field | Type | Notes |
| --- | --- | --- |
| `url` | string | *Required.* Where the bytes are POSTed (`Content-Type: application/octet-stream`). `{agent}` expands to the run's Agent name and `{event}` to the watch's event name, each URL-encoded — a watch is declared once per recipe, while its destination is usually per run. |
| `headers_secret` | string | Optional. A key in the `agent-secrets` Secret holding a header block sent with the upload, resolved exactly as a sink's `headers_secret`. |

```yaml
output:
  watch:
    - event: report.ready
      path: out/report.md
      upload:
        url: https://files.example.com/runs/{agent}/{event}
        headers_secret: files-auth
```

Uploads are capped at 64 MiB by default; set `MAX_UPLOAD_BYTES` (bytes) in `resources.env` to change
it. A larger file is not sent and reports `reason: "too-large"`; an upload that is refused, or stays
unreachable or failing through its retries, reports `reason: "upload-failed"`. See [file events](./notification-api.md#file-events).

The events delivered to these `sinks` — their envelope, lifecycle and `stream-json` payloads,
and the HTTP delivery contract — are documented in the
[Notification API](./notification-api.md) reference.

### `spec.delivery.pullRequest`

Opens a GitHub pull request from a successful run's commits. A `courier` container pushes the branch
and calls the API, so the agent container gets no token that can push. See
[Open pull requests](../tasks/open-pull-requests.md).

| Field | Type | Default | Notes |
| --- | --- | --- | --- |
| `base` | string |  | *Required.* Branch the pull request merges into. |
| `titleTemplate` | string |  | *Required.* Pull request title; `{placeholder}` tokens filled from Agent `parameters`. |
| `draft` | bool | `false` | Open the pull request as a draft. |
| `apiUrl` | string | `https://api.github.com` | GitHub REST API base URL, for GitHub Enterprise. |

The pull request comes from the first `resources.repos` entry, authenticated with its `token_secret` or
the run's credential broker. It needs `execution: interactive`, a repo, and either a `token_secret` or
a `git_credential_url` parameter; otherwise the Agent fails with the reason before a Job is created.
