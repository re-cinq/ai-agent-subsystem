#!/usr/bin/env bash
# Controller integration test on a real cluster (kind or minikube), hermetic — no API key, no
# network in the run pod. It builds the controller + agent images, swaps the agent
# CLI for a deterministic mock, then drives Agents end to end through two scenarios:
#   A) controller wiring: Job creation with an owner reference, status moving
#      Pending -> Running -> Succeeded, status.output/exitCode enriched from the pod,
#      and owner-reference garbage collection.
#   B) credential path: an `agent-secrets` Secret -> ANTHROPIC_API_KEY env var (via
#      secretKeyRef) reaches the agent child (kubelet -> pod -> supervisor -> child),
#      proven with a fake key the mock asserts before it Succeeds.
#   D) realtime: with the realtime component applied, a realtime Agent takes prompts
#      through the controller's prompt API, records its session id, ends on close as
#      Succeeded, and refuses a finished run (409) or a caller without the token (401).
#   H) a Station template with host access fails its Agent with the reason, and no Job.
#   I) agent CLI versions: a codex-cli set in the agent-subsystem-versions ConfigMap reaches
#      the next run's init.
#   E) API versions: a v1alpha1 Agent is accepted with a deprecation warning, reads back
#      at both v1alpha1 and v1beta1, and the controller runs it to Succeeded.
#   G) GitHub webhooks: with the webhooks component applied, a signed issues.labeled delivery
#      to a github AgentSpawner creates one Agent with the issue parameters that Succeeds; its
#      redelivery creates none, a bad signature is 401 and an unknown spawner 404.
#   C) scale (opt-in, LOAD=<N>): drive N Agents through one Station and assert they all
#      reach Succeeded while the controller stays Ready — exercises the informer-cache
#      reconcile loop at hundreds of Agents. Off unless LOAD is set; needs pod capacity.
#
#   env: CLUSTER_TOOL (kind|minikube, default kind), CLUSTER (cluster/profile name),
#        KEEP=1 (don't tear down), REBUILD=1 (force image rebuilds), LOAD=<N> (run
#        Scenario C with N Agents), CONTROLLER_IMAGE, AGENT_IMAGE.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo"
# shellcheck source=lib/cluster.sh
. scripts/lib/cluster.sh

install_subsystem "$itest_image"

echo "== Scenario A: controller wiring (mock agent, no secret) =="
agent=mock-run
k apply -f - <<'YAML'
apiVersion: agents.re-cinq.com/v1beta1
kind: AgentDefinition
metadata: { name: mock-writer, namespace: ai-agents }
spec:
  model: gpt-mock          # routes to the Codex adapter -> the baked mock `codex`
  prompt: "say hello"
  output: { format: stream-json, sinks: [{ type: stdout }] }
---
apiVersion: agents.re-cinq.com/v1beta1
kind: Station
metadata: { name: mock-station, namespace: ai-agents }
spec:
  agentDefRef: mock-writer
  deadlineMinutes: 5
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: agent
          image: ai-agent:itest      # has libssl3 for the staged supervisor + the mock
          imagePullPolicy: IfNotPresent
---
apiVersion: agents.re-cinq.com/v1beta1
kind: Agent
metadata: { name: mock-run, namespace: ai-agents }
spec: { stationRef: mock-station }
YAML

echo "== wait for $agent to reach a terminal phase (<=4m) =="
phase="$(wait_terminal "$agent")"

echo "== assertions =="
[ "$phase" = "Succeeded" ] || fail "agent phase is '$phase', expected Succeeded"

job="$(k -n ai-agents get agent "$agent" -o jsonpath='{.status.jobName}')"
[ "$job" = "agent-job-mock-run" ] || fail "jobName '$job'"
owner="$(k -n ai-agents get job "$job" -o jsonpath='{.metadata.ownerReferences[0].controller}')"
[ "$owner" = "true" ] || fail "job ownerReference controller=$owner"

exit_code="$(k -n ai-agents get agent "$agent" -o jsonpath='{.status.exitCode}')"
[ "$exit_code" = "0" ] || fail "status.exitCode=$exit_code"
output="$(k -n ai-agents get agent "$agent" -o jsonpath='{.status.output}')"
echo "$output" | grep -q "hello from the mock agent" || fail "status.output missing the agent's events"
echo "  PASS  Pending -> Running -> Succeeded, owned Job, status.output + exitCode enriched"

echo "== owner-reference GC: deleting the Agent removes its Job =="
k -n ai-agents delete agent "$agent" --wait=true
sleep 3
k -n ai-agents get job "$job" >/dev/null 2>&1 && fail "Job not garbage-collected" || true
echo "  PASS  Job garbage-collected via ownerReference"

echo "== Scenario H: a Station template with host access fails its Agent, with no Job =="
agent=host-escape-run
k apply -f - <<'YAML'
apiVersion: agents.re-cinq.com/v1beta1
kind: Station
metadata: { name: host-escape-station, namespace: ai-agents }
spec:
  agentDefRef: mock-writer
  template:
    spec:
      hostNetwork: true
      containers:
        - { name: agent, image: ai-agent:itest, imagePullPolicy: IfNotPresent }
---
apiVersion: agents.re-cinq.com/v1beta1
kind: Agent
metadata: { name: host-escape-run, namespace: ai-agents }
spec: { stationRef: host-escape-station }
YAML
phase="$(wait_terminal "$agent")"
[ "$phase" = "Failed" ] || fail "host-escape agent phase is '$phase', expected Failed"
reason="$(k -n ai-agents get agent "$agent" -o jsonpath='{.status.failureReason}')"
[ "$reason" = "Station template must not enable hostNetwork on an agent run pod" ] || fail "failureReason '$reason'"
k -n ai-agents get job "agent-job-$agent" >/dev/null 2>&1 && fail "a Job was created for a refused template" || true
k -n ai-agents delete agent "$agent" --wait=true
k -n ai-agents delete station host-escape-station
echo "  PASS  refused template: Agent Failed with the reason, no Job"

echo "== Scenario I: the versions ConfigMap decides the CLI version the next run installs =="
# Scenario A ran without the ConfigMap, on the compiled default. A refused version shows that
# the init read the key, without a download.
agent=cli-version-run
k apply -f deploy/versions.yaml
k -n ai-agents patch configmap agent-subsystem-versions --type merge -p '{"data":{"codex-cli":"latest"}}'
k apply -f - <<'YAML'
apiVersion: agents.re-cinq.com/v1beta1
kind: Agent
metadata: { name: cli-version-run, namespace: ai-agents }
spec: { stationRef: mock-station }
YAML
phase="$(wait_terminal "$agent")"
[ "$phase" = "Failed" ] || fail "cli-version agent phase is '$phase', expected Failed"
init_log="$(k -n ai-agents logs "job/agent-job-$agent" -c init)"
echo "$init_log" | grep -q "agent-subsystem-versions key codex-cli holds 'latest'" \
	|| fail "the init did not refuse the ConfigMap's version (log: $init_log)"
k -n ai-agents delete agent "$agent" --wait=true
k apply -f deploy/versions.yaml
echo "  PASS  the init read codex-cli from the ConfigMap and refused 'latest'"

echo "== Scenario E: a v1alpha1 manifest is still served, deprecated, and runs =="
agent=legacy-run
warnings="$(k apply -f - 2>&1 >/dev/null <<'YAML'
apiVersion: agents.re-cinq.com/v1alpha1
kind: Agent
metadata: { name: legacy-run, namespace: ai-agents }
spec: { stationRef: mock-station }
YAML
)"
echo "$warnings" | grep -q "agents.re-cinq.com/v1alpha1 Agent is deprecated" \
	|| fail "no deprecation warning for a v1alpha1 apply (got: $warnings)"
k -n ai-agents get agents.v1alpha1.agents.re-cinq.com "$agent" >/dev/null 2>&1 || fail "not readable at v1alpha1"
k -n ai-agents get agents.v1beta1.agents.re-cinq.com "$agent" >/dev/null || fail "not readable at v1beta1"
phase="$(wait_terminal "$agent")"
[ "$phase" = "Succeeded" ] || fail "v1alpha1 agent phase is '$phase', expected Succeeded"
k -n ai-agents delete agent "$agent" --wait=true
echo "  PASS  v1alpha1 apply warns, reads at both versions, and runs to Succeeded"

echo "== Scenario F: an every-minute AgentSpawner creates an owned, labelled Agent that succeeds =="
agent=mock-spawner
k apply -f - <<'YAML'
apiVersion: agents.re-cinq.com/v1beta1
kind: AgentSpawner
metadata: { name: mock-spawner, namespace: ai-agents }
spec:
  stationRef: mock-station
  schedule: "* * * * *"
  parameters: { topic: itest }
YAML
# The first slot is the next whole minute after creation, picked up by the next 15s tick.
for _ in $(seq 1 30); do
	sleep 5
	agent="$(k -n ai-agents get asp mock-spawner -o jsonpath='{.status.lastAgent}')"
	[ -n "$agent" ] && break
done
[ -n "$agent" ] || fail "no Agent spawned within 150s"
echo "   spawned $agent"
phase="$(wait_terminal "$agent")"
[ "$phase" = "Succeeded" ] || fail "spawned agent phase is '$phase', expected Succeeded"
spawned="$(k -n ai-agents get agent "$agent" \
	-o jsonpath='{.metadata.labels.agents\.re-cinq\.com/spawner} {.metadata.ownerReferences[0].kind} {.spec.parameters.topic}')"
[ "$spawned" = "mock-spawner AgentSpawner itest" ] || fail "spawned agent label/owner/parameters: '$spawned'"
k -n ai-agents delete asp mock-spawner --wait=true
for _ in $(seq 1 12); do
	k -n ai-agents get agent "$agent" >/dev/null 2>&1 || break
	sleep 5
done
k -n ai-agents get agent "$agent" >/dev/null 2>&1 && fail "spawned Agent not garbage-collected with its spawner"
echo "  PASS  spawner created $agent on schedule; it Succeeded and was deleted with the spawner"

echo "== Scenario B: credential path (agent-secrets -> ANTHROPIC_API_KEY -> agent child) =="
# Prove the production credential chain end to end with a FAKE key and no network:
# the controller injects ANTHROPIC_API_KEY from the `agent-secrets` Secret via
# secretKeyRef, the kubelet resolves it, the supervisor inherits it and passes it to
# the agent child. The mock `codex` (AGENT_EXPECT_API_KEY set below) exits non-zero
# unless the value it sees equals the one the Secret carried, so Succeeded proves the
# whole chain. Cross-channel by design: AGENT_EXPECT_API_KEY arrives as a literal env,
# ANTHROPIC_API_KEY via the Secret -> equality is a real check, not a tautology. Keep
# model gpt-mock: a real claude-* model would run the real Claude CLI baked into the
# agent image instead of the mock, which calls the API and breaks hermeticity.
agent=secret-run
fake_key=sk-ant-itest-FAKE-9f3a
k -n ai-agents create secret generic agent-secrets --from-literal=ANTHROPIC_API_KEY="$fake_key"
k apply -f - <<YAML
apiVersion: agents.re-cinq.com/v1beta1
kind: AgentDefinition
metadata: { name: secret-writer, namespace: ai-agents }
spec:
  model: gpt-mock
  prompt: "say hello"
  resources:
    secrets: [{ name: ANTHROPIC_API_KEY, ref: ANTHROPIC_API_KEY }]
    env: [{ name: AGENT_EXPECT_API_KEY, value: $fake_key }]
  output: { format: stream-json, sinks: [{ type: stdout }] }
---
apiVersion: agents.re-cinq.com/v1beta1
kind: Station
metadata: { name: secret-station, namespace: ai-agents }
spec:
  agentDefRef: secret-writer
  deadlineMinutes: 5
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: agent
          image: ai-agent:itest    # no ~/.claude mount: auth must come only from the Secret
          imagePullPolicy: IfNotPresent
---
apiVersion: agents.re-cinq.com/v1beta1
kind: Agent
metadata: { name: secret-run, namespace: ai-agents }
spec: { stationRef: secret-station }
YAML

echo "== assert the rendered Job carries both env channels =="
# Guard against the vacuous pass (#86): the mock only compares the keys when
# AGENT_EXPECT_API_KEY is set, so a controller that silently drops resources.env
# and resources.secrets (the #85 parser bug) produced a Job with neither variable
# and the run "Succeeded" without checking anything. Assert the wiring on the Job
# spec itself, from outside the channel under test, before trusting the outcome.
job=agent-job-$agent
for _ in $(seq 1 24); do
	k -n ai-agents get job "$job" >/dev/null 2>&1 && break
	sleep 5
done
secret_key="$(k -n ai-agents get job "$job" -o jsonpath='{.spec.template.spec.containers[?(@.name=="agent")].env[?(@.name=="ANTHROPIC_API_KEY")].valueFrom.secretKeyRef.key}' 2>/dev/null || true)"
[ "$secret_key" = "ANTHROPIC_API_KEY" ] || fail "Job spec has no ANTHROPIC_API_KEY secretKeyRef env (resources.secrets dropped?)"
expect_env="$(k -n ai-agents get job "$job" -o jsonpath='{.spec.template.spec.containers[?(@.name=="agent")].env[?(@.name=="AGENT_EXPECT_API_KEY")].value}' 2>/dev/null || true)"
[ "$expect_env" = "$fake_key" ] || fail "Job spec has no AGENT_EXPECT_API_KEY literal env (resources.env dropped?) -> the mock's key check would be skipped"
echo "  PASS  Job spec carries the secretKeyRef and the literal expectation env"

echo "== wait for $agent to reach a terminal phase (<=4m) =="
phase="$(wait_terminal "$agent")"

echo "== assertions =="
# Succeeded is reachable only if the exact fake key reached the agent child; the mock
# exits 7 (-> Failed) on an unset or mismatched ANTHROPIC_API_KEY.
[ "$phase" = "Succeeded" ] || fail "agent phase is '$phase', expected Succeeded (injected ANTHROPIC_API_KEY did not reach the agent child)"
exit_code="$(k -n ai-agents get agent "$agent" -o jsonpath='{.status.exitCode}')"
[ "$exit_code" = "0" ] || fail "status.exitCode=$exit_code (mock exits 7 on a missing/wrong key)"
output="$(k -n ai-agents get agent "$agent" -o jsonpath='{.status.output}')"
echo "$output" | grep -q "hello from the mock agent" || fail "status.output missing the agent's events"
job="$(k -n ai-agents get agent "$agent" -o jsonpath='{.status.jobName}')"
owner="$(k -n ai-agents get job "$job" -o jsonpath='{.metadata.ownerReferences[0].controller}')"
[ "$owner" = "true" ] || fail "job ownerReference controller=$owner"
echo "  PASS  agent-secrets -> ANTHROPIC_API_KEY reached the agent child; run Succeeded"

echo "== Scenario D: realtime session through the controller's prompt API =="
agent=rt-run
api_token="itest-api-token"
k -n ai-agents create secret generic agent-realtime \
	--from-literal=api-token="$api_token" --from-literal=signing-key="itest-signing-key"
k apply -f deploy/components/realtime/service.yaml -f deploy/components/realtime/networkpolicy.yaml
k -n ai-agents patch deploy/agent-controller --type=strategic \
	--patch-file deploy/components/realtime/realtime-enabled-patch.yaml
k -n ai-agents rollout status deploy/agent-controller --timeout=90s

k apply -f - <<'YAML'
apiVersion: agents.re-cinq.com/v1beta1
kind: AgentDefinition
metadata: { name: rt-writer, namespace: ai-agents }
spec:
  model: gpt-mock          # the baked mock `codex`: one process per turn
  prompt: "first"
  execution: realtime
  realtime: { idleTimeoutMinutes: 5 }
---
apiVersion: agents.re-cinq.com/v1beta1
kind: Station
metadata: { name: rt-station, namespace: ai-agents }
spec:
  agentDefRef: rt-writer
  deadlineMinutes: 10
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: agent
          image: ai-agent:itest
          imagePullPolicy: IfNotPresent
---
apiVersion: agents.re-cinq.com/v1beta1
kind: Agent
metadata: { name: rt-run, namespace: ai-agents }
spec: { stationRef: rt-station }
YAML

k -n ai-agents port-forward svc/agent-controller-api 18082:8082 >/dev/null 2>&1 &
forward_pid=$!
trap 'kill "$forward_pid" 2>/dev/null; cleanup' EXIT

# post <action> [token] [body] -> HTTP status of POST /v1/namespaces/ai-agents/agents/<agent>/<action>
post() {
	curl -s -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer ${2-$api_token}" \
		-H 'Content-Type: application/json' -d "${3-}" \
		"http://127.0.0.1:18082/v1/namespaces/ai-agents/agents/${agent}/$1"
}

echo "== wait for the session to serve prompts (<=3m) =="
start=$SECONDS
until [ "$(post prompt "$api_token" '{"prompt":"second"}')" = "202" ]; do
	[ $((SECONDS - start)) -ge 180 ] && fail "the session never accepted a prompt"
	sleep 3
done
echo "  PASS  prompt accepted through the controller (202)"

pod="$(k -n ai-agents get pods -l job-name=agent-job-rt-run -o jsonpath='{.items[0].metadata.name}')"
start=$SECONDS
until k -n ai-agents logs "$pod" -c agent 2>/dev/null | grep -q 'echo:second'; do
	[ $((SECONDS - start)) -ge 60 ] && fail "the posted prompt never reached the agent"
	sleep 2
done
k -n ai-agents logs "$pod" -c agent | grep -q 'echo:first' || fail "the definition's prompt was not the first turn"
k -n ai-agents logs "$pod" -c agent | grep -q '"kind":"turn","turn":2,"status":"completed","ok":true' \
	|| fail "turn 2 did not complete ok"
echo "  PASS  first and posted turns ran in the pod"

session="$(k -n ai-agents get agent "$agent" -o jsonpath='{.status.sessionId}')"
[ "$session" = "mock-thread" ] || fail "live status.sessionId '$session', expected mock-thread"
[ "$(post prompt wrong '{"prompt":"x"}')" = "401" ] || fail "a caller without the API token was not refused"
echo "  PASS  status.sessionId recorded live; wrong token refused (401)"

[ "$(post close)" = "202" ] || fail "close was not accepted"
phase="$(wait_terminal "$agent")"
[ "$phase" = "Succeeded" ] || fail "closed session is '$phase', expected Succeeded"
session="$(k -n ai-agents get agent "$agent" -o jsonpath='{.status.sessionId}')"
[ "$session" = "mock-thread" ] || fail "final status.sessionId '$session', expected mock-thread"
[ "$(post prompt "$api_token" '{"prompt":"late"}')" = "409" ] || fail "a finished session was not refused (409)"
echo "  PASS  close ends the session Succeeded with its sessionId; a finished session is refused (409)"

echo "== Scenario G: a signed GitHub issues.labeled delivery starts exactly one run =="
webhook_secret="itest-webhook-secret"
delivery=itest-delivery-1
agent="gh-spawner-${delivery}"
k -n ai-agents patch secret agent-secrets --type=merge -p "{\"stringData\":{\"github-webhook\":\"${webhook_secret}\"}}"
k apply -f deploy/components/webhooks/service.yaml -f deploy/components/webhooks/secret-reader-rbac.yaml
k -n ai-agents patch deploy/agent-controller --type=strategic \
	--patch-file deploy/components/webhooks/webhooks-enabled-patch.yaml
k -n ai-agents rollout status deploy/agent-controller --timeout=90s

k apply -f - <<'YAML'
apiVersion: agents.re-cinq.com/v1beta1
kind: AgentDefinition
metadata: { name: gh-fixer, namespace: ai-agents }
spec:
  model: gpt-mock          # the mock echoes its prompt, so status.output shows the issue fields
  prompt: "fix #{issue_number}: {issue_title}"
  output: { format: stream-json, sinks: [{ type: stdout }] }
---
apiVersion: agents.re-cinq.com/v1beta1
kind: Station
metadata: { name: gh-station, namespace: ai-agents }
spec:
  agentDefRef: gh-fixer
  deadlineMinutes: 5
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: agent
          image: ai-agent:itest
          imagePullPolicy: IfNotPresent
---
apiVersion: agents.re-cinq.com/v1beta1
kind: AgentSpawner
metadata: { name: gh-spawner, namespace: ai-agents }
spec:
  stationRef: gh-station
  github: { secretRef: github-webhook, events: [issues.labeled], label: agent, repository: octo/app }
YAML
k apply -f - >/dev/null 2>&1 <<'YAML' && fail "a spawner with neither schedule nor github was accepted"
apiVersion: agents.re-cinq.com/v1beta1
kind: AgentSpawner
metadata: { name: no-trigger, namespace: ai-agents }
spec: { stationRef: gh-station }
YAML
echo "  PASS  a spawner with neither schedule nor github is rejected at admission"

k -n ai-agents port-forward svc/agent-controller-webhooks 18083:8083 >/dev/null 2>&1 &
webhook_pid=$!
trap 'kill "$forward_pid" "$webhook_pid" 2>/dev/null; cleanup' EXIT

payload='{"action":"labeled","label":{"name":"agent"},"issue":{"number":42,"title":"Crash on start","body":"It crashes.","html_url":"https://github.com/octo/app/issues/42","labels":[{"name":"agent"}]},"repository":{"full_name":"octo/app"}}'
# deliver <delivery-id> [secret] [spawner] -> HTTP status of the signed issues delivery
deliver() {
	local signature
	signature="sha256=$(printf '%s' "$payload" | openssl dgst -sha256 -hmac "${2-$webhook_secret}" | sed 's/^.* //')"
	curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' \
		-H 'X-GitHub-Event: issues' -H "X-GitHub-Delivery: $1" -H "X-Hub-Signature-256: $signature" \
		--data-binary "$payload" "http://127.0.0.1:18083/v1/namespaces/ai-agents/agentspawners/${3-gh-spawner}/github"
}

start=$SECONDS
until [ "$(deliver "$delivery" wrong-secret)" = "401" ]; do
	[ $((SECONDS - start)) -ge 60 ] && fail "the webhook receiver never answered a bad signature with 401"
	sleep 2
done
echo "  PASS  a delivery signed with the wrong secret is refused (401)"
[ "$(deliver "$delivery" "$webhook_secret" no-such-spawner)" = "404" ] || fail "an unknown spawner was not 404"
echo "  PASS  an unknown spawner is 404"

[ "$(deliver "$delivery")" = "201" ] || fail "the signed delivery did not create a run (201)"
[ "$(deliver "$delivery")" = "200" ] || fail "the redelivery was not answered 200 as already started"
runs="$(k -n ai-agents get agents -l agents.re-cinq.com/spawner=gh-spawner -o name | wc -l)"
[ "$runs" -eq 1 ] || fail "expected one Agent for the delivery, found $runs"
echo "  PASS  a signed delivery creates $agent (201); its redelivery creates none (200)"

phase="$(wait_terminal "$agent")"
[ "$phase" = "Succeeded" ] || fail "webhook agent phase is '$phase', expected Succeeded"
started="$(k -n ai-agents get agent "$agent" -o jsonpath='{.spec.parameters.issue_number} {.spec.parameters.repo} {.spec.targetRepo} {.metadata.labels.agents\.re-cinq\.com/github-delivery}')"
[ "$started" = "42 octo/app octo/app $delivery" ] || fail "webhook agent parameters/targetRepo/label: '$started'"
k -n ai-agents get agent "$agent" -o jsonpath='{.status.output}' | grep -q 'echo:fix #42: Crash on start' \
	|| fail "the prompt did not render the issue fields"
echo "  PASS  the run Succeeded with the issue parameters rendered into its prompt"

# Scenario C: scale. Opt-in (LOAD=<N>), not run in CI — it needs a cluster with the
# pod capacity to drain N run pods. Proves the watch + cache reconcile loop drives
# hundreds of Agents to terminal without the controller falling over: the watch
# resumes from resourceVersion (no full replay per reconnect) and concurrency/pruning
# read the cache instead of re-listing per reconcile, while a ~15s poll lists once and
# reconciles all as the safety net. History limits are set high so terminal Agents are
# not pruned out from under the terminal-count below.
if [ "${LOAD:-0}" -gt 0 ]; then
	load_n="${LOAD}"
	echo "== Scenario C: load — ${load_n} Agents through one Station (opt-in) =="
	k apply -f - <<'YAML'
apiVersion: agents.re-cinq.com/v1beta1
kind: AgentDefinition
metadata: { name: load-writer, namespace: ai-agents }
spec:
  model: gpt-mock
  prompt: "say hello"
  output: { format: stream-json, sinks: [{ type: stdout }] }
---
apiVersion: agents.re-cinq.com/v1beta1
kind: Station
metadata: { name: load-station, namespace: ai-agents }
spec:
  agentDefRef: load-writer
  deadlineMinutes: 5
  successfulRunsHistoryLimit: 100000
  failedRunsHistoryLimit: 100000
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: agent
          image: ai-agent:itest
          imagePullPolicy: IfNotPresent
YAML

	echo "== create ${load_n} Agents =="
	for i in $(seq 1 "$load_n"); do
		printf 'apiVersion: agents.re-cinq.com/v1beta1\nkind: Agent\nmetadata: { name: load-%s, namespace: ai-agents }\nspec: { stationRef: load-station }\n---\n' "$i"
	done | k apply -f - >/dev/null
	echo "  created ${load_n} Agents"

	load_phases() {
		k -n ai-agents get agents \
			-o jsonpath='{range .items[?(@.spec.stationRef=="load-station")]}{.status.phase}{"\n"}{end}'
	}
	# maxConcurrentRuns is unset, so throughput is bounded only by the cluster's pod
	# capacity; budget generously and scale with N.
	deadline=$(( load_n * 6 + 180 ))
	start=$SECONDS
	while :; do
		terminal="$(load_phases | grep -cE 'Succeeded|Failed' || true)"
		echo "   terminal=${terminal}/${load_n} (t=$((SECONDS - start))s)" >&2
		[ "$terminal" -ge "$load_n" ] && break
		[ $((SECONDS - start)) -ge "$deadline" ] && { echo "FAIL: only ${terminal}/${load_n} terminal after ${deadline}s"; exit 1; }
		sleep 5
	done

	failed="$(load_phases | grep -c 'Failed' || true)"
	[ "$failed" = "0" ] || { echo "FAIL: ${failed} load Agents reached Failed"; exit 1; }

	# The controller must have stayed Ready throughout — no crash/restart under load.
	ready="$(k -n ai-agents get pods -l agents.re-cinq.com/component=controller -o jsonpath='{.items[*].status.containerStatuses[0].ready}')"
	echo "$ready" | grep -q false && { echo "FAIL: a controller pod is not Ready"; exit 1; } || true
	restarts="$(k -n ai-agents get pods -l agents.re-cinq.com/component=controller -o jsonpath='{.items[*].status.containerStatuses[0].restartCount}')"
	echo "  PASS  ${load_n} Agents all Succeeded; controller Ready, restartCounts=[${restarts}]"
fi

echo "ALL PASSED"
