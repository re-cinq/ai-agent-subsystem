module agent_pod_compute_acceptance_test;

version (unittest):

import std.conv : to;
import std.exception : enforce;
import std.string : lineSplitter, startsWith, strip;
import fluent.asserts;
import vibe.data.json : Json, parseJsonString;

import agentcore.batch.provider : BatchPoll, BatchProvider, BatchRequest, BatchState;
import agentcore.core.types : Phase;
import agentcore.core.vendor : Vendor;
import agentcore.crds.agent : Agent;
import agentcore.crds.agent_definition : AgentDefinition;
import agentcore.crds.enums : Execution;
import agentcore.crds.secret_ref : SecretRef;
import agentcore.crds.station : Station;
import agentcore.kube.jobs : jobNameFor;
import agentcore.kube.kubeclient : KubeClient, NotFound, PodResult;
import agentcore.reconcile.reconcile : JobOutcome, JobState;
import agentcore.reconcile.reconcile_driver : BatchConfig, reconcileAgent;
import metrics : renderMetrics, resetMetrics;
import runmetrics : recordRunEffect;

private final class AcceptanceKubeClient : KubeClient
{
	Station station;
	AgentDefinition definition;
	bool stationMissing;
	JobOutcome outcome;
	string podNameValue = "agent-pod";
	PodResult podResultValue;
	string[string] secrets;

	override Station getStation(string ns, string name)
	{
		enforce(!stationMissing, new NotFound("station " ~ name ~ " not found"));
		return station;
	}

	override AgentDefinition getAgentDefinition(string ns, string name)
	{
		return definition;
	}

	override void createJob(string ns, Json job)
	{
	}

	override void createPodDisruptionBudget(string ns, Json budget)
	{
	}

	override JobOutcome jobOutcome(string ns, string jobName)
	{
		return outcome;
	}

	override void patchAgentStatus(string ns, string name, Json statusPatch)
	{
	}

	override void patchAgent(string ns, string name, Json patch)
	{
	}

	override void deleteAgent(string ns, string name, string resourceVersion = "")
	{
	}

	override string podNameForJob(string ns, string jobName)
	{
		return podNameValue;
	}

	override PodResult podResult(string ns, string podName)
	{
		return podResultValue;
	}

	override string secretValue(string ns, string name, string key)
	{
		const value = (name ~ "/" ~ key) in secrets;
		enforce(value !is null, new NotFound("secret " ~ name ~ "/" ~ key ~ " not found"));
		return *value;
	}
}

private final class AcceptanceBatchProvider : BatchProvider
{
	BatchPoll pollResult;

	string submit(BatchRequest request)
	{
		return "msgbatch_1";
	}

	BatchPoll poll(string id)
	{
		return pollResult;
	}

	void cancel(string id)
	{
	}

	void cleanup(string id)
	{
	}
}

private double seriesValue(string metricsText, string metricName, string model)
{
	const prefix = metricName ~ `{model="` ~ model ~ `"} `;
	foreach (line; metricsText.lineSplitter)
	{
		if (line.startsWith(prefix))
			return line[prefix.length .. $].strip.to!double;
	}
	assert(false, "missing series " ~ prefix ~ " in: " ~ metricsText);
}

private Agent runningPodAgent(string name, string stationRef, string startedAt, string modelOverride = "")
{
	Agent agent;
	agent.metadata.name = name;
	agent.metadata.uid = "uid-" ~ name;
	agent.spec.stationRef = stationRef;
	agent.spec.model = modelOverride;
	agent.status.phase = Phase.running;
	agent.status.jobName = jobNameFor(name);
	agent.status.startedAt = startedAt;
	return agent;
}

unittest // completed run pods record CPU-seconds and memory-byte-seconds counters by resolved model on /metrics
{
	resetMetrics();

	auto client = new AcceptanceKubeClient;
	client.station.metadata.name = "stn";
	client.station.spec.agentDefRef = "def";
	client.station.spec.template_ = parseJsonString(
		`{"spec":{"containers":[{"name":"agent","image":"node:22","resources":{"requests":{"cpu":"500m","memory":"512Mi"}}}]}}`);
	client.definition.metadata.name = "def";
	client.definition.spec.model = "claude-sonnet-4-6";
	client.definition.spec.prompt = "Fix it";
	client.outcome = JobOutcome(JobState.succeeded, 0, "", "done");
	client.podResultValue = PodResult(0, "done");

	// Run 1: 100s with definition model claude-sonnet-4-6 -> 50 cpu-s, 512Mi * 100 byte-s.
	const run1 = runningPodAgent("run-1", "stn", "2026-10-09T10:00:00Z");
	const effect1 = reconcileAgent(client, "ai-agents", run1, "agent-img", "2026-10-09T10:01:40Z", [run1]);
	recordRunEffect(run1, effect1, "2026-10-09T10:01:40Z");

	// Run 2: 20s on the same model -> accumulates onto the existing counters.
	const run2 = runningPodAgent("run-2", "stn", "2026-10-09T10:05:00Z");
	const effect2 = reconcileAgent(client, "ai-agents", run2, "agent-img", "2026-10-09T10:05:20Z", [run2]);
	recordRunEffect(run2, effect2, "2026-10-09T10:05:20Z");

	// Run 3: 10s with Agent.spec.model override -> distinct series for gpt-5.
	const run3 = runningPodAgent("run-3", "stn", "2026-10-09T10:10:00Z", "gpt-5");
	const effect3 = reconcileAgent(client, "ai-agents", run3, "agent-img", "2026-10-09T10:10:10Z", [run3]);
	recordRunEffect(run3, effect3, "2026-10-09T10:10:10Z");

	const text = renderMetrics();

	text.should.contain("# TYPE agent_pod_cpu_seconds_total counter");
	text.should.contain("# TYPE agent_pod_memory_byte_seconds_total counter");

	seriesValue(text, "agent_pod_cpu_seconds_total", "claude-sonnet-4-6").should.be.approximately(60.0, 1e-4);
	const expectedSonnetMem = 512.0 * 1024.0 * 1024.0 * 120.0;
	seriesValue(text, "agent_pod_memory_byte_seconds_total", "claude-sonnet-4-6")
		.should.be.approximately(expectedSonnetMem, expectedSonnetMem * 1e-4);

	seriesValue(text, "agent_pod_cpu_seconds_total", "gpt-5").should.be.approximately(5.0, 1e-4);
	const expectedGptMem = 512.0 * 1024.0 * 1024.0 * 10.0;
	seriesValue(text, "agent_pod_memory_byte_seconds_total", "gpt-5")
		.should.be.approximately(expectedGptMem, expectedGptMem * 1e-4);
}

unittest // failed run pods still record compute, while runs that never ran a pod do not
{
	resetMetrics();

	auto client = new AcceptanceKubeClient;
	client.station.metadata.name = "stn";
	client.station.spec.agentDefRef = "def";
	client.station.spec.template_ = parseJsonString(
		`{"spec":{"containers":[{"name":"agent","image":"node:22","resources":{"requests":{"cpu":"250m","memory":"256Mi"}}}]}}`);
	client.definition.metadata.name = "def";
	client.definition.spec.model = "claude-opus-4-6";
	client.definition.spec.prompt = "Fix it";
	client.outcome = JobOutcome(JobState.failed, 137, "BackoffLimitExceeded", "");
	client.podResultValue = PodResult(137, "killed");

	// Failed pod: 40s at 250m CPU and 256Mi memory -> 10 cpu-s, 256Mi * 40 byte-s.
	const failedRun = runningPodAgent("run-failed", "stn", "2026-10-09T11:00:00Z");
	const failedEffect = reconcileAgent(client, "ai-agents", failedRun, "agent-img", "2026-10-09T11:00:40Z",
		[failedRun]);
	recordRunEffect(failedRun, failedEffect, "2026-10-09T11:00:40Z");

	// Missing-ref Pending failure: never started a pod.
	client.stationMissing = true;
	Agent missingRun;
	missingRun.metadata.name = "run-missing";
	missingRun.spec.stationRef = "missing-stn";
	missingRun.status.phase = Phase.pending;
	const missingEffect = reconcileAgent(client, "ai-agents", missingRun, "agent-img", "2026-10-09T11:01:00Z",
		[missingRun]);
	recordRunEffect(missingRun, missingEffect, "2026-10-09T11:01:00Z");

	// Pure batch run completing without falling back to a pod: never ran a pod.
	client.stationMissing = false;
	client.definition.spec.model = "claude-haiku-4-5";
	client.definition.spec.execution = Execution.batch;
	client.definition.spec.resources.secrets = [SecretRef("ANTHROPIC_API_KEY", "anthropic-key")];
	client.secrets["agent-secrets/anthropic-key"] = "sk-ant-test";

	auto batchProvider = new AcceptanceBatchProvider;
	batchProvider.pollResult = BatchPoll(BatchState.failed, Json.undefined, "bad request");
	Agent batchRun;
	batchRun.metadata.name = "run-batch";
	batchRun.metadata.uid = "uid-batch";
	batchRun.spec.stationRef = "stn";
	batchRun.status.phase = Phase.running;
	batchRun.status.batchId = "msgbatch_1";
	batchRun.status.batchProvider = "anthropic";
	batchRun.status.startedAt = "2026-10-09T11:02:00Z";
	const batchEffect = reconcileAgent(client, "ai-agents", batchRun, "agent-img", "2026-10-09T11:04:00Z",
		[batchRun], BatchConfig((Vendor vendor, string apiKey) => cast(BatchProvider) batchProvider));
	recordRunEffect(batchRun, batchEffect, "2026-10-09T11:04:00Z");

	const text = renderMetrics();

	seriesValue(text, "agent_pod_cpu_seconds_total", "claude-opus-4-6").should.be.approximately(10.0, 1e-4);
	const expectedOpusMem = 256.0 * 1024.0 * 1024.0 * 40.0;
	seriesValue(text, "agent_pod_memory_byte_seconds_total", "claude-opus-4-6")
		.should.be.approximately(expectedOpusMem, expectedOpusMem * 1e-4);

	text.should.not.contain(`agent_pod_cpu_seconds_total{model="claude-haiku-4-5"}`);
	text.should.not.contain(`agent_pod_memory_byte_seconds_total{model="claude-haiku-4-5"}`);
}

unittest // a run whose Station is gone when its pod ends records no pod compute series
{
	import agentcore.reconcile.reconcile : ActionKind;

	resetMetrics();

	auto client = new AcceptanceKubeClient;
	client.stationMissing = true;
	client.outcome = JobOutcome(JobState.succeeded, 0, "", "done");
	client.podResultValue = PodResult(0, "done");

	const run = runningPodAgent("run-orphan", "gone-stn", "2026-10-09T12:00:00Z");
	const effect = reconcileAgent(client, "ai-agents", run, "agent-img", "2026-10-09T12:01:00Z", [run]);
	recordRunEffect(run, effect, "2026-10-09T12:01:00Z");

	effect.decision.kind.should.equal(ActionKind.complete);
	effect.ranPod.should.equal(false);
	const text = renderMetrics();
	text.should.not.contain("agent_pod_cpu_seconds_total{");
	text.should.not.contain("agent_pod_memory_byte_seconds_total{");
}
