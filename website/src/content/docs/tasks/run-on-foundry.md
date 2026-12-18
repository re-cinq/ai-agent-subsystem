---
title: Run on Microsoft Foundry
description: Point Claude Code, Codex and Pi runs at Microsoft Foundry by adding entries to the agent-secrets Secret.
---

Claude Code, Codex and Pi runs can call models deployed in Microsoft Foundry. The switch is a set of
entries in the `agent-secrets` Secret of the `ai-agents` namespace. Claude Code and Codex
definitions do not change; a Pi definition maps one key, see [Pi](#pi).
There is no Helm value to set, no controller setting and no restart.

## Prepare Azure

1. In your Foundry resource, create one deployment per model your definitions use. Name each
   deployment exactly after the model id in the definition (for example `claude-sonnet-4-6`). The
   definition's `model` reaches the CLI unchanged, so a deployment with another name is not found.
   For a Pi model the deployment is named after the part behind the provider: `claude-sonnet-4-6`
   for `pi/anthropic/claude-sonnet-4-6`.
2. Pin each deployment to a model version, so a change on the Azure side does not change what your
   runs call.
3. Copy the endpoint and a key of the resource. The endpoint for Claude Code ends in
   `.services.ai.azure.com/anthropic`. The endpoint for Codex ends in `.openai.azure.com/openai/v1`.

The vendors describe the Azure side in detail.

- [Claude Code on Microsoft Foundry](https://code.claude.com/docs/en/microsoft-foundry)
- [Codex with Azure OpenAI in Foundry](https://learn.microsoft.com/en-us/azure/foundry/openai/how-to/codex)

## Switch on

Patch the Secret. Replace the placeholders with your endpoints and keys.

```sh
kubectl -n ai-agents patch secret agent-secrets --type=merge -p '{
  "stringData": {
    "AGENT_PROVIDER":             "foundry",
    "ANTHROPIC_FOUNDRY_BASE_URL": "https://my-foundry.services.ai.azure.com/anthropic",
    "ANTHROPIC_FOUNDRY_API_KEY":  "<foundry key>",
    "AZURE_OPENAI_BASE_URL":      "https://my-foundry.openai.azure.com/openai/v1",
    "AZURE_OPENAI_API_KEY":       "<azure openai key>"
  }
}'
```

`AGENT_PROVIDER: foundry` switches all three harnesses. A cluster that runs only some of them adds
only the addresses and keys those need.

| Entry | Needed for | Value |
| --- | --- | --- |
| `AGENT_PROVIDER` | all | `foundry`, the only value supported |
| `ANTHROPIC_FOUNDRY_BASE_URL` | Claude Code, Pi `pi/anthropic/...` | Foundry endpoint for Claude |
| `ANTHROPIC_FOUNDRY_API_KEY` | Claude Code, Pi `pi/anthropic/...` | key of the Foundry resource |
| `AZURE_OPENAI_BASE_URL` | Codex, Pi `pi/openai/...` and `pi/azure/...` | Azure OpenAI endpoint, ending in `/openai/v1` |
| `AZURE_OPENAI_API_KEY` | Codex, Pi `pi/openai/...` and `pi/azure/...` | key of the Azure OpenAI resource |

The Secret of a Foundry-only cluster looks like this. It is also in
[`examples/foundry/agent-secrets.yaml`](https://github.com/re-cinq/ai-agent-subsystem/blob/main/examples/foundry/agent-secrets.yaml)
with placeholder values. Never commit real keys.

```yaml
apiVersion: v1
kind: Secret
metadata:
  name: agent-secrets
  namespace: ai-agents
type: Opaque
stringData:
  # The switch. Remove this entry and runs use the vendors' own APIs again.
  AGENT_PROVIDER: foundry

  # Claude Code
  ANTHROPIC_FOUNDRY_BASE_URL: https://my-foundry.services.ai.azure.com/anthropic
  ANTHROPIC_FOUNDRY_API_KEY: 3xAmPlEfOuNdRyKeY0000000000000000

  # Codex (the URL must end in /openai/v1)
  AZURE_OPENAI_BASE_URL: https://my-foundry.openai.azure.com/openai/v1
  AZURE_OPENAI_API_KEY: 3xAmPlEaZuReOpEnAiKeY00000000000

  # No Anthropic or OpenAI key is needed. Other entries stay as they are, for example:
  # GITHUB_TOKEN: ghp_...
```

On a Foundry-only cluster, remove `ANTHROPIC_API_KEY` and `OPENAI_API_KEY` from the Secret. Then
no run can fall back to a leftover vendor key.

## Keep it across upgrades

The chart in this repository never creates or changes `agent-secrets`, so upgrades and controller
restarts leave your entries alone. Whether a patch stays depends on how the Secret came to exist.

If you made the Secret by hand with `kubectl create secret`, a patch stays until you change it.

If another tool generates the Secret, the tool overwrites a patch at its next sync. External
Secrets, Sealed Secrets and a manifest synced by Argo CD all work this way. Add the entries at that
source.

To see whether something manages the Secret, print its owner references, annotations and labels.

```sh
kubectl -n ai-agents get secret agent-secrets -o jsonpath='{.metadata.ownerReferences}{"\n"}{.metadata.annotations}{"\n"}{.metadata.labels}'
```

Owner references, or annotations and labels that name one of those tools, mean it is managed.

## Check it

Launch a run of an existing definition that uses a Claude or Codex model, for example the
[story-writer example](https://github.com/re-cinq/ai-agent-subsystem/tree/main/examples).

```sh
examples/run-agent.sh story-writer title="The Last Lighthouse"
kubectl -n ai-agents get agents -w
```

When the run ends, read the run pod's log.

```sh
kubectl -n ai-agents logs job/agent-job-<agent-name>
```

The run reaches `Succeeded`, or it fails with a message from the model endpoint. An authentication
or not-found error that names your Azure endpoint shows the run reached Foundry. An error that
names `api.anthropic.com` or `api.openai.com` shows it did not.

A run whose supervisor refuses the provider ends `Failed` and emits an `agent`/`failed` event with
reason `provider`. See [Troubleshooting](#troubleshooting).

Test with real Azure resources before you switch a cluster that others depend on.

## Switch off

Remove `AGENT_PROVIDER`. Runs use the vendors' own APIs again, so the vendor keys must be in the
Secret.

```sh
kubectl -n ai-agents patch secret agent-secrets --type=merge -p '{"data":{"AGENT_PROVIDER":null}}'
```

The patch names `data`. Kubernetes uses `stringData` only as an input for writing values, so a
`null` there removes nothing.

## What the system does with the entries

The controller cannot read `agent-secrets`, so it decides nothing. It adds each entry to Claude
Code, Codex and Pi run pods as an optional secret reference. Kubernetes sets the variable only if the
entry exists. The pod then acts on `AGENT_PROVIDER`.

| | Claude Code | Codex | Pi |
| --- | --- | --- | --- |
| Entries offered | `AGENT_PROVIDER`, `ANTHROPIC_FOUNDRY_BASE_URL`, `ANTHROPIC_FOUNDRY_API_KEY`, `ANTHROPIC_FOUNDRY_API_KEY_HEADER` | `AGENT_PROVIDER`, `AZURE_OPENAI_BASE_URL`, `AZURE_OPENAI_API_KEY`, `AZURE_OPENAI_API_KEY_HEADER` | `AGENT_PROVIDER`, `ANTHROPIC_FOUNDRY_BASE_URL`, `ANTHROPIC_FOUNDRY_API_KEY`, `AZURE_OPENAI_BASE_URL`, `AZURE_OPENAI_API_KEY`, `AZURE_OPENAI_API_KEY_HEADER` |
| What `foundry` does | The supervisor sets `CLAUDE_CODE_USE_FOUNDRY=1` before it starts the CLI. | The init container writes a provider block into `~/.codex/config.toml`. | The init container writes `~/.pi/agent/models.json`; see [Pi](#pi). |

For Codex the init container writes this block, in the run pod's `~/.codex/config.toml`. The line
`model_provider = "foundry"` goes first, then any content the file already had, then the table.

```toml
model_provider = "foundry"

[model_providers.foundry]
name = "Azure OpenAI"
base_url = "https://my-foundry.openai.azure.com/openai/v1"
env_key = "AZURE_OPENAI_API_KEY"
wire_api = "responses"
```

The key is never written to the file. `env_key` only names the variable Codex reads it from. If the
file already holds `[model_providers.foundry]`, the init step leaves it alone.

The vendor key of Claude Code and Codex (`ANTHROPIC_API_KEY`, `OPENAI_API_KEY` and its
`CODEX_API_KEY` copy) is an optional reference in the pod. A missing one no longer blocks the pod from starting. The run starts, and the
CLI reports the authentication error.

`AGENT_PROVIDER` is controller-owned. An entry of that name in a definition's `resources.env` or
`resources.secrets` is ignored, so a recipe cannot switch providers.

## Pi

Pi reaches Foundry through its own providers, chosen by the model id:

| Model id | On a Foundry cluster |
| --- | --- |
| `pi/anthropic/<model>` | Pi's `anthropic` provider, pointed at `ANTHROPIC_FOUNDRY_BASE_URL` |
| `pi/openai/<model>` | Pi's `openai` provider, pointed at `AZURE_OPENAI_BASE_URL` |
| `pi/azure/<deployment>` | Pi's own `azure` provider, which reads `AZURE_OPENAI_BASE_URL` and `AZURE_OPENAI_API_KEY` itself, with or without `AGENT_PROVIDER` |
| any other `pi/...` | unaffected |

With `AGENT_PROVIDER: foundry` the init container writes the run pod's `~/.pi/agent/models.json`,
one entry per base URL the Secret holds:

```json
{"providers":{"anthropic":{"baseUrl":"https://my-foundry.services.ai.azure.com/anthropic","apiKey":"$ANTHROPIC_FOUNDRY_API_KEY"},"openai":{"baseUrl":"https://my-foundry.openai.azure.com/openai/v1","apiKey":"$AZURE_OPENAI_API_KEY"}}}
```

The key is never written to the file. `"$ANTHROPIC_FOUNDRY_API_KEY"` is a reference that Pi
resolves from the environment when it starts. The init step replaces the whole file on every run.

Unlike Claude Code and Codex, a Pi definition must map its key, because the key a Pi run needs
depends on the provider in its model id. A Pi definition without a key fails before any Job starts
with `pi model <model> needs a resources.secrets entry named <name>`. On a Foundry cluster, map the
Foundry key; it is accepted in place of the vendor key:

```yaml
spec:
  model: pi/anthropic/claude-sonnet-4-6
  resources:
    secrets:
      - name: ANTHROPIC_FOUNDRY_API_KEY
        ref: ANTHROPIC_FOUNDRY_API_KEY
```

For a `pi/openai/...` or `pi/azure/...` model, map `AZURE_OPENAI_API_KEY` the same way.

## Behind an API gateway

An API gateway in front of the Foundry resource, such as Azure API Management, often takes the key
only in a header of its own (`x-api-key`, `Ocp-Apim-Subscription-Key`) and refuses
`Authorization: Bearer` and `api-key`. Put the gateway's routes in the two `*_BASE_URL` entries,
the key the gateway expects in the two `*_API_KEY` entries, and name its header:

```sh
kubectl -n ai-agents patch secret agent-secrets --type=merge -p '{"stringData":{
  "AZURE_OPENAI_API_KEY_HEADER":"x-api-key",
  "ANTHROPIC_FOUNDRY_API_KEY_HEADER":"x-api-key"}}'
```

| Entry | Unset | Set |
| --- | --- | --- |
| `AZURE_OPENAI_API_KEY_HEADER` | Codex sends the key as `Authorization: Bearer`; the ModelCatalog probe sends it in `api-key`. | Codex and the probe send the key in that header, and no `Authorization` or `api-key`. |
| `ANTHROPIC_FOUNDRY_API_KEY_HEADER` | The ModelCatalog probe sends the key in `api-key`. | The probe sends the key in that header. |

Claude Code itself is not steered by an entry: on Foundry it sends the key in `x-api-key`, so it
passes a gateway that takes that header and no other. Pi's `pi/anthropic/...` runs send it the
same way.

For `pi/openai/...` runs the Codex entry adds `"headers":{"x-api-key":"$AZURE_OPENAI_API_KEY"}`
to the `openai` entry of `models.json`. Pi still sends `Authorization: Bearer` as well, so a gateway
that refuses a request carrying both does not work with Pi.

With the Codex entry set, the provider block holds
`env_http_headers = { "x-api-key" = "AZURE_OPENAI_API_KEY" }` in place of the `env_key` line. The
key still stays out of the file. A header name may hold letters, digits, `-` and `_`. Any other
value fails the Codex init step, and is the ModelCatalog entry's `error`, with
`... is not an HTTP header name`; the value itself is never printed. Whitespace around the name,
a trailing newline included, counts as such a value.

Two things to know before you set the Codex entry:

- Codex drops `Authorization` when an endpoint redirects it to another host, but carries any other
  header along. With the entry set, a redirect to another host therefore receives the key, and
  nothing in the run pod stops that: its egress allows public HTTPS. Only the gateway issues such a
  redirect, so point `AZURE_OPENAI_BASE_URL` at a gateway route that answers itself.
- If the run's `~/.codex/config.toml` already holds `[model_providers.foundry]`, for example from a
  hook bundle, the init step does not rewrite it. With the entry set it then fails with
  `AZURE_OPENAI_API_KEY_HEADER is set, but ... already holds [model_providers.foundry] that does
  not send the key in that header alone`, unless that table holds the same `env_http_headers` line
  and no `env_key`.

## Limits

- API keys only. Entra ID is not supported.
- [Batch runs](./batch-runs.md) and the [ModelCatalog](../reference/crd-modelcatalog.md) still call
  the vendor APIs.
- Gemini and OpenCode runs are unaffected, and so are Pi runs on other providers.
- One provider per cluster. You cannot choose per Station or per definition.
- Foundry is the only provider. LiteLLM, Bedrock and Vertex are not supported.
- The deployment name must equal the model id. There is no mapping between them.

## Troubleshooting

| Symptom | Cause and fix |
| --- | --- |
| Run `Failed`, `agent`/`failed` event with reason `provider`, log line `unsupported AGENT_PROVIDER '<value>' (supported: foundry)` | `AGENT_PROVIDER` holds another value. Set it to `foundry` or remove it. Codex reports the same message from its init container. |
| Codex init fails with `AGENT_PROVIDER=foundry needs AZURE_OPENAI_BASE_URL in agent-secrets` | The Secret has no `AZURE_OPENAI_BASE_URL`. Add it. |
| Pi init fails with `AGENT_PROVIDER=foundry needs ANTHROPIC_FOUNDRY_BASE_URL or AZURE_OPENAI_BASE_URL in agent-secrets` | The Secret has neither base URL. Add the one your Pi models need. |
| Pi init fails with `... in agent-secrets is not a URL Pi can take` | The base URL holds a `"`, a backslash or a control character, often a pasted trailing newline. Set the plain URL. |
| Agent `Failed` before any Job with `pi model <model> needs a resources.secrets entry named <name>` | The Pi definition maps no key. Map the Foundry key, see [Pi](#pi). |
| 401 or 403 from the endpoint | The key is wrong, belongs to another resource, or is missing. Check `ANTHROPIC_FOUNDRY_API_KEY` or `AZURE_OPENAI_API_KEY`. A `401` naming a missing subscription key comes from a gateway that wants the key in its own header: see [Behind an API gateway](#behind-an-api-gateway). |
| Codex or Pi init fails with `AZURE_OPENAI_API_KEY_HEADER in agent-secrets is not an HTTP header name` | The entry holds something other than a header name, for example a key or `x-api-key: value`. Set it to the name alone. |
| Authentication error naming a vendor key | The run did not use Foundry. Check that the `AGENT_PROVIDER` entry exists and, for a managed Secret, that it was added at the source. |
| 404 or a DNS error | The URL is wrong, the Codex URL lacks `/openai/v1`, or no deployment is named after the model id the definition uses. |

Secret changes reach new runs only. A run that already started keeps the values it started with.
