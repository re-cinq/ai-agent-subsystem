# @re-cinq/agent-contracts

TypeScript types and a thin, typed client for the [ai-agent-subsystem](https://github.com/re-cinq/ai-agent-subsystem) Custom Resources: **Agent**, **Station**, **AgentDefinition**, **ModelCatalog** and **AgentSpawner** (API group `agents.re-cinq.com/v1beta1`).

The types are generated directly from the D source structs that define the CRDs, so they cannot drift from the controller. A CI drift check fails the build if the committed output stops matching the model.

## Install

```sh
npm install @re-cinq/agent-contracts
```

## What you get

- **Types** for every resource and nested field: `Agent`, `Station`, `AgentDefinition`, their `*Spec`/`*Status` shapes, the `ModelCatalog`, `ModelCatalogStatus`, `VendorModels` and `ModelInfo` types, the `AgentSpawner`, `AgentSpawnerSpec` and `AgentSpawnerStatus` types, and the string-literal unions (`Phase`, `ConcurrencyPolicy`, `SpawnerConcurrencyPolicy`, `PermissionMode`, ...).
- **Constants**: `GROUP`, `VERSION`, `DEFAULT_NAMESPACE`.
- **`AgentContractsClient`** — create/read/list Agents, server-side-apply Stations and AgentDefinitions, and read the ModelCatalog.
- **Helpers**: `isTerminal(agent)` and `waitForAgent(client, name, options?)`.

The client takes a `KubeTransport` you supply, so its logic stays decoupled from any particular HTTP stack and is deterministically testable with an in-memory fake — no cluster, no mocks.

## Types only

If you just need to type Kubernetes objects (e.g. to validate YAML or build a UI form), import the types and ignore the client:

```ts
import type { AgentDefinition, Station, Agent, Phase } from "@re-cinq/agent-contracts";

const recipe: AgentDefinition = {
  metadata: { name: "bug-fixer" },
  spec: {
    model: "claude-sonnet-4-6",
    prompt: "Fix the bug described in issue {issue}.",
    allowed_tools: ["bash", "edit"],
  },
};
```

## Using the client

The client speaks to the Kubernetes API through a `KubeTransport` — one method that turns a `KubeRequest` into a `KubeResponse`. Here is a minimal `fetch`-based transport:

```ts
import { AgentContractsClient, type KubeTransport } from "@re-cinq/agent-contracts";

const transport: KubeTransport = {
  async request({ method, path, query, body, contentType }) {
    const url = new URL(path, "https://your-kube-apiserver");
    for (const [key, value] of Object.entries(query ?? {})) {
      url.searchParams.set(key, value);
    }
    const res = await fetch(url, {
      method,
      headers: {
        Authorization: `Bearer ${process.env.KUBE_TOKEN}`,
        ...(body ? { "Content-Type": contentType ?? "application/json" } : {}),
      },
      body: body ? JSON.stringify(body) : undefined,
    });
    return { status: res.status, body: await res.json() };
  },
};
```

Then launch a run and wait for it to finish:

```ts
import { AgentContractsClient, waitForAgent } from "@re-cinq/agent-contracts";

const client = new AgentContractsClient(transport, "ai-agents");

const run = await client.createAgent({
  metadata: { generateName: "fix-bug-" },
  spec: {
    stationRef: "bug-fixer",
    targetRepo: "re-cinq/ai-agent-subsystem",
    parameters: { issue: "123" },
  },
});

const finished = await waitForAgent(client, run.metadata!.name!);
console.log(finished.status?.phase, finished.status?.prUrl);
```

An AgentDefinition is a reusable recipe, so a run's own repositories, conversation, output, secrets and
env go on `spec` of the Agent (`repos`, `conversation`, `output`, `secrets`, `env`) and win over the
recipe's value when set:

```ts
await client.createAgent({
  metadata: { generateName: "review-" },
  spec: {
    stationRef: "repo-reviewer",
    repos: [{ name: "app", url: "https://github.com/example/app", token_secret: "RUN_1_TOKEN" }],
    conversation: { id: "eng-101", pin: "eng-101" },
    output: { sinks: [{ type: "http", url: "https://collector.example.com/runs/eng-101" }] },
  },
});
```

`status.prUrl` is set when the Station's AgentDefinition has `spec.delivery.pullRequest`
(`DeliverySpec`, `PullRequestDelivery`): the run's commits are pushed and opened as a pull request.

### API surface

| Member | Purpose |
| --- | --- |
| `new AgentContractsClient(transport, namespace?)` | Bind a transport to a namespace (defaults to `ai-agents`). |
| `createAgent(agent)` | Create one Agent run. |
| `getAgent(name)` | Read one Agent by name. |
| `findAgents(labelSelector)` | List Agents matching a Kubernetes label selector. |
| `getModelCatalog()` | Read the `default` ModelCatalog in the client's namespace: the models the subsystem can run. Throws on a 404 when the controller runs without the model-catalog component. |
| `applyStation(station)` | Server-side apply a Station. |
| `applyAgentDefinition(def)` | Server-side apply an AgentDefinition. |
| `isTerminal(agent)` | `true` once `status.phase` is `Succeeded` or `Failed`. |
| `waitForAgent(client, name, options?)` | Poll `getAgent` until terminal; `options` are `attempts`, `intervalMs`, and an injectable `sleep`. |

A non-2xx response throws an `Error` with the status code and body.

The two checks the client uses are exported too, for code that talks to the API server through the
same transport:

| Function | Purpose |
| --- | --- |
| `enforce(value, message)` | Returns `value` without `null` and `undefined` in its type. Throws an `Error` with `message` when it is falsy, so `0` and `""` throw too. |
| `enforceHTTPSuccess(response)` | Returns the `body` of a 2xx response. Throws an `Error` with the status code and body for any other status. |

## License

Apache-2.0
