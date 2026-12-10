---
title: Define a recipe
description: "Author an AgentDefinition: the reusable task recipe."
---

An [AgentDefinition](../concepts/agentdefinition.md) describes a task once so many
runs can reuse it. Here is a minimal bug-fixer recipe.

```yaml
apiVersion: agents.re-cinq.com/v1beta1
kind: AgentDefinition
metadata:
  name: bug-fixer
spec:
  description: Fix a referenced bug on a repository branch.
  model: claude-sonnet-4-6
  prompt: |
    Fix bug {ticket} on repository {repo}, branch {branch}.
    Make the smallest change that resolves the issue and keep the tests green.
  permission_mode: auto
  allowed_tools:
    - Read
    - Edit
    - Bash(npm run test:*)
  disallowed_tools:
    - Bash(rm *)
  max_turns: 40
  output:
    format: stream-json
    sinks:
      - type: stdout
```

## Notes

- **`{ticket}`, `{repo}`, `{branch}`** are placeholders filled from an Agent's `parameters`; see
  [Prompt templating](../reference/prompt-templating.md).
- **`permission_mode: auto`** (the default) enforces the `allowed_tools` / `disallowed_tools` lists.
  Use `bypass` to grant all tools.
- **`modelFallback`** names a second model, for example `modelFallback: claude-haiku-4-5`. When the
  agent CLI fails on `model`, the run restarts once on it; see
  [Fallback model](../concepts/agent-runtime.md#fallback-model).
- **Beyond the minimum**, `resources` can also declare `mcp_servers` (see
  [Connect MCP servers](./connect-mcp-servers.md)), `skills` / `skills_source`
  (a source also supplies the vendor's hook bundle, see
  [hooks](../concepts/agent-runtime.md#hooks)), and a `conversation` to continue, and `output` can
  declare `watch` entries for files the run is expected to produce. See the
  [AgentDefinition CRD](../reference/crd-agentdefinition.md).
- The recipe is environment-independent: no image, no namespace, no credentials. Those belong to the
  [Station](../concepts/station.md).

Apply it:

```sh
kubectl apply -f bug-fixer.yaml
kubectl get agentdefinitions
```

Next, pair it with a runtime in [Create a station](./create-a-station.md).
