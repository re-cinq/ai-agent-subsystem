module runmetrics;

import std.datetime.systime : SysTime;

import agentcore.core.types : Phase;
import agentcore.crds.agent : Agent;
import agentcore.output.usage : costByModel, tokensByModel;
import agentcore.reconcile.reconcile : ActionKind;
import agentcore.reconcile.reconcile_driver : ReconcileEffect;
import metrics : recordAgentCost, recordAgentTokens, recordBatchCleanupFailure, recordPodCompute, recordRunCompleted, recordRunDuration,
	recordRunFailure, recordRunKilledWithoutUsage, recordRunQueued;

/// Turn what one reconcile decided into the run metrics: a start records how long
/// the Agent waited since its creation; a terminal transition records the run's
/// phase and exit code, its duration since `startedAt` when it ran at all, and the
/// kind of reason it ended with, if any. A run preempted under the Replace policy is
/// deleted at Running and gets no terminal status, so its only trace is the failure
/// kind and cancellation recorded here. `now` is the RFC3339 timestamp the status
/// patch carried, so the metric and the status agree to the second.
void recordRunEffect(const Agent agent, const ReconcileEffect effect, string now) nothrow
{
	if (effect.batchCleanupFailed)
		recordBatchCleanupFailure();
	final switch (effect.decision.kind)
	{
	case ActionKind.none:
	case ActionKind.pollBatch:
	case ActionKind.batchFallbackStart:
	case ActionKind.batchFallbackWait:
	case ActionKind.modelFallbackStart:
		break;
	case ActionKind.startRun:
	case ActionKind.submitBatch:
		recordRunQueued(secondsBetween(agent.metadata.creationTimestamp, now));
		break;
	case ActionKind.replaceRun:
	case ActionKind.replaceWithBatch:
		recordRunQueued(secondsBetween(agent.metadata.creationTimestamp, now));
		recordRunFailure("preempted", "infrastructure");
		recordRunKilledWithoutUsage("cancelled");
		break;
	case ActionKind.failMissingRef:
		recordRunCompleted(cast(string) effect.decision.phase, effect.decision.exitCode);
		recordRunFailure("missing_ref", "infrastructure");
		break;
	case ActionKind.complete:
	case ActionKind.batchTimeoutFail:
		if (effect.decision.kind == ActionKind.complete)
			recordUsage(effect.decision.output);
		recordRunCompleted(cast(string) effect.decision.phase, effect.decision.exitCode);
		const duration = secondsBetween(agent.status.startedAt, now);
		recordRunDuration(cast(string) effect.decision.phase, duration);
		if (effect.ranPod && duration > 0 && duration < double.infinity)
			recordPodCompute(effect.podModel, effect.podCpuCores * duration, effect.podMemoryBytes * duration);
		if (effect.decision.failureReason.length)
			recordRunFailure(effect.decision.phase == Phase.failed ? "job_failed" : "output_unavailable", failureReasonClass(effect));
		if (effect.decision.killedWithoutUsage.length)
			recordRunKilledWithoutUsage(effect.decision.killedWithoutUsage);
		break;
	}
}

/// Reasoning level label: no CRD sets a reasoning level and no CLI report carries one.
private enum noReasoning = "none";

/// Count the tokens and the list-price cost of each model in the CLI's usage report in
/// `output`; a model that reported no cost records none, since unknown is not zero.
void recordUsage(string output) nothrow
{
	try
	{
		foreach (cost; costByModel(output))
			recordAgentCost(cost.model, cost.usd);
		foreach (tokens; tokensByModel(output))
		{
			recordAgentTokens(tokens.model, noReasoning, "in", tokens.input);
			recordAgentTokens(tokens.model, noReasoning, "out", tokens.output);
			recordAgentTokens(tokens.model, noReasoning, "cache_read", tokens.cacheRead);
			recordAgentTokens(tokens.model, noReasoning, "cache_write", tokens.cacheWrite);
		}
	}
	catch (Exception)
	{
	}
}

/// The reason class of a run that ended with a failure: a timed-out batch is a timeout,
/// otherwise the class the reconcile read from the Job and its pod, and `agent` when none.
private string failureReasonClass(const ReconcileEffect effect) nothrow
{
	if (effect.decision.kind == ActionKind.batchTimeoutFail)
		return "timeout";
	return effect.failureClass.length ? effect.failureClass : "agent";
}

/// Seconds from one RFC3339 timestamp to another; 0 when either is missing or
/// unreadable, because a dropped sample is better than a crashed reconcile.
double secondsBetween(string from, string until) nothrow
{
	if (from.length == 0 || until.length == 0)
		return 0;
	try
	{
		const elapsed = SysTime.fromISOExtString(until) - SysTime.fromISOExtString(from);
		return elapsed.total!"msecs" / 1000.0;
	}
	catch (Exception)
		return 0;
}

version (unittest) import fluent.asserts;
version (unittest) import metrics : renderMetrics, resetMetrics;
version (unittest) import agentcore.reconcile.reconcile : Decision;

unittest
{
	secondsBetween("2026-10-09T10:00:00Z", "2026-10-09T10:02:30Z").should.equal(150);
	secondsBetween("", "2026-10-09T10:02:30Z").should.equal(0);
	secondsBetween("not a time", "2026-10-09T10:02:30Z").should.equal(0);
}

unittest
{
	// A run whose startedAt is after the terminal timestamp (clock skew across a leader
	// change) adds no negative compute: Prometheus counters must never decrease.
	resetMetrics();
	Agent agent;
	agent.status.startedAt = "2026-10-09T10:01:00Z";
	auto effect = ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.succeeded));
	effect.ranPod = true;
	effect.podModel = "skewed";
	effect.podCpuCores = 0.5;
	effect.podMemoryBytes = 1000;

	recordRunEffect(agent, effect, "2026-10-09T10:00:00Z");

	const text = renderMetrics();
	text.should.not.contain(`agent_pod_cpu_seconds_total{model="skewed"} -`);
	text.should.not.contain(`agent_pod_memory_byte_seconds_total{model="skewed"} -`);
}

unittest
{
	// A pod run's requests times its duration land on the model's compute counters.
	resetMetrics();
	Agent agent;
	agent.status.startedAt = "2026-10-09T10:00:00Z";
	auto effect = ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.succeeded));
	effect.ranPod = true;
	effect.podModel = "claude-sonnet-4-6";
	effect.podCpuCores = 0.5;
	effect.podMemoryBytes = 1000;

	recordRunEffect(agent, effect, "2026-10-09T10:01:00Z");

	const text = renderMetrics();
	text.should.contain(`agent_pod_cpu_seconds_total{model="claude-sonnet-4-6"} 30`);
	text.should.contain(`agent_pod_memory_byte_seconds_total{model="claude-sonnet-4-6"} 60000`);
}

unittest
{
	resetMetrics();
	Agent agent;
	agent.metadata.name = "run-1";
	agent.metadata.creationTimestamp = "2026-10-09T10:00:00Z";
	agent.status.startedAt = "2026-10-09T10:00:05Z";

	recordRunEffect(agent, ReconcileEffect(true, "", Decision(ActionKind.startRun, Phase.running)),
		"2026-10-09T10:00:05Z");
	recordRunEffect(agent, ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.failed, 1, "boom")),
		"2026-10-09T10:10:05Z");

	const text = renderMetrics();

	text.should.contain("controller_run_queue_seconds_count 1");
	text.should.contain(`controller_run_queue_seconds_bucket{le="8"} 1`);
	text.should.contain(`controller_runs_completed_total{phase="Failed",exit_code="1"} 1`);
	text.should.contain(`controller_run_duration_seconds_sum{phase="Failed"} 600`);
	text.should.contain(`controller_run_failures_total{kind="job_failed",reason="agent"} 1`);
}

unittest
{
	// A missing reference never ran: counted as completed, no duration observed. A
	// preemption leaves no terminal status: counted as a failure kind and cancelled
	// without usage.
	resetMetrics();
	Agent agent;
	agent.metadata.creationTimestamp = "2026-10-09T10:00:00Z";

	recordRunEffect(agent, ReconcileEffect(false, "", Decision(ActionKind.failMissingRef, Phase.failed)),
		"2026-10-09T10:00:01Z");
	recordRunEffect(agent, ReconcileEffect(true, "old-run", Decision(ActionKind.replaceRun, Phase.running)),
		"2026-10-09T10:00:02Z");

	const text = renderMetrics();

	text.should.contain(`controller_runs_completed_total{phase="Failed",exit_code="0"} 1`);
	text.should.not.contain("controller_run_duration_seconds_count");
	text.should.contain(`controller_run_failures_total{kind="missing_ref",reason="infrastructure"} 1`);
	text.should.contain(`controller_run_failures_total{kind="preempted",reason="infrastructure"} 1`);
	text.should.contain(`agent_runs_killed_without_usage_total{reason="cancelled"} 1`);
	text.should.contain("controller_run_queue_seconds_count 1");
}

unittest // effect with a failed batch cleanup counts controller_batch_cleanup_failures_total 1
{
	resetMetrics();
	auto effect = ReconcileEffect(false, "", Decision(ActionKind.none, Phase.succeeded));
	effect.batchCleanupFailed = true;

	recordRunEffect(Agent.init, effect, "2026-10-09T10:00:00Z");

	renderMetrics().should.contain("controller_batch_cleanup_failures_total 1");
}

unittest // a model fallback start leaves the queue wait metric unchanged, since it is not a run leaving the queue
{
	resetMetrics();
	Agent agent;
	agent.metadata.creationTimestamp = "2026-10-09T10:00:00Z";
	const before = renderMetrics();

	recordRunEffect(agent, ReconcileEffect(true, "", Decision(ActionKind.modelFallbackStart, Phase.running)),
		"2026-10-09T10:05:00Z");

	renderMetrics().should.equal(before);
}

unittest // malformed lines and a non-object modelUsage record no cost
{
	resetMetrics();
	recordUsage("not json\n{\"type\":\"result\",\"modelUsage\":3}\n{\"type\":\"result\",\"modelUsage\":{\"m\":{\"costUSD\":\"x\"}}}");
	renderMetrics().should.not.contain("agent_cost_usd_total");
}

unittest // a timed-out batch and a Job classed as timed out both record reason="timeout"
{
	resetMetrics();
	Agent agent;
	agent.status.startedAt = "2026-10-09T10:00:00Z";

	recordRunEffect(agent, ReconcileEffect(false, "", Decision(ActionKind.batchTimeoutFail, Phase.failed, 1,
		"batch timed out")), "2026-10-09T11:00:00Z");
	auto timeoutEffect = ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.failed, 124,
		"BackoffLimitExceeded"));
	timeoutEffect.failureClass = "timeout";
	recordRunEffect(agent, timeoutEffect, "2026-10-09T11:00:00Z");

	const text = renderMetrics();
	text.should.contain(`controller_run_failures_total{kind="job_failed",reason="timeout"} 2`);
}

unittest // a run that ended killed without usage counts agent_runs_killed_without_usage_total by reason
{
	resetMetrics();
	Agent agent;
	auto decision = Decision(ActionKind.complete, Phase.failed, 137, "oom");
	decision.killedWithoutUsage = "oom";

	recordRunEffect(agent, ReconcileEffect(false, "", decision), "2026-10-09T10:00:00Z");
	recordRunEffect(agent, ReconcileEffect(true, "old-batch", Decision(ActionKind.replaceWithBatch, Phase.running)),
		"2026-10-09T10:00:01Z");

	const text = renderMetrics();
	text.should.contain("# TYPE agent_runs_killed_without_usage_total counter");
	text.should.contain(`agent_runs_killed_without_usage_total{reason="oom"} 1`);
	text.should.contain(`agent_runs_killed_without_usage_total{reason="cancelled"} 1`);
}
