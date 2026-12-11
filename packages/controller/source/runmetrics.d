module runmetrics;

import std.datetime.systime : SysTime;

import agentcore.core.types : Phase;
import agentcore.crds.agent : Agent;
import agentcore.reconcile.reconcile : ActionKind;
import agentcore.reconcile.reconcile_driver : ReconcileEffect;
import std.json : JSONType, JSONValue, parseJSON;
import std.string : lineSplitter;

import metrics : recordAgentTokens, recordBatchCleanupFailure, recordRunCompleted, recordRunDuration, recordRunFailure, recordRunQueued;

/// Turn what one reconcile decided into the run metrics: a start records how long
/// the Agent waited since its creation; a terminal transition records the run's
/// phase and exit code, its duration since `startedAt` when it ran at all, and the
/// kind of reason it ended with, if any. A run preempted under the Replace policy is
/// deleted at Running and gets no terminal status, so its only trace is the failure
/// kind recorded here. `now` is the RFC3339 timestamp the status patch carried, so
/// the metric and the status agree to the second.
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
		recordRunFailure("preempted");
		break;
	case ActionKind.failMissingRef:
		recordRunCompleted(cast(string) effect.decision.phase, effect.decision.exitCode);
		recordRunFailure("missing_ref");
		break;
	case ActionKind.complete:
	case ActionKind.batchTimeoutFail:
		if (effect.decision.kind == ActionKind.complete)
			recordTokenUsage(effect.decision.output);
		recordRunCompleted(cast(string) effect.decision.phase, effect.decision.exitCode);
		recordRunDuration(cast(string) effect.decision.phase, secondsBetween(agent.status.startedAt, now));
		if (effect.decision.failureReason.length)
			recordRunFailure(effect.decision.phase == Phase.failed ? "job_failed" : "output_unavailable");
		break;
	}
}

/// Reasoning level label when the CLI report carries none.
private enum noReasoning = "none";

/// Count the tokens of the CLI's final usage report in `output`: a Claude `result`
/// (per model, from `modelUsage`) or a Gemini `result` (from `stats.models`), either
/// bare or inside the supervisor's `{"source":...,"event":...}` envelope. Only
/// `result` lines count, so intermediate assistant reports are not double-counted.
void recordTokenUsage(string output) nothrow
{
	try
	{
		foreach (line; output.lineSplitter)
		{
			JSONValue root;
			try
				root = parseJSON(line);
			catch (Exception)
				continue;
			if (root.type != JSONType.object)
				continue;
			if (auto envelope = "event" in root.object)
				if (envelope.type == JSONType.object)
					root = *envelope;
			if (root.type != JSONType.object || tokenField(root, "type") != "result")
				continue;
			if (auto usage = "modelUsage" in root.object)
				recordModels(*usage, "inputTokens", "outputTokens", "cacheReadInputTokens", "cacheCreationInputTokens");
			else if (auto stats = "stats" in root.object)
				if (stats.type == JSONType.object)
					if (auto models = "models" in stats.object)
						recordModels(*models, "input_tokens", "output_tokens", "cached", "");
		}
	}
	catch (Exception)
	{
	}
}

private void recordModels(const JSONValue models, string inKey, string outKey, string readKey, string writeKey)
{
	if (models.type != JSONType.object)
		return;
	foreach (model, usage; models.object)
	{
		if (usage.type != JSONType.object)
			continue;
		recordAgentTokens(model, noReasoning, "in", tokenCount(usage, inKey));
		recordAgentTokens(model, noReasoning, "out", tokenCount(usage, outKey));
		recordAgentTokens(model, noReasoning, "cache_read", tokenCount(usage, readKey));
		recordAgentTokens(model, noReasoning, "cache_write", tokenCount(usage, writeKey));
	}
}

private string tokenField(const JSONValue object, string key)
{
	if (auto value = key in object.object)
		if (value.type == JSONType.string)
			return value.str;
	return "";
}

private double tokenCount(const JSONValue object, string key)
{
	if (key.length == 0)
		return 0;
	auto value = key in object.object;
	if (value is null)
		return 0;
	switch (value.type)
	{
	case JSONType.integer:
		return value.integer;
	case JSONType.uinteger:
		return value.uinteger;
	case JSONType.float_:
		return value.floating;
	default:
		return 0;
	}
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
	text.should.contain(`controller_run_failures_total{kind="job_failed"} 1`);
}

unittest
{
	// A missing reference never ran: counted as completed, no duration observed. A
	// preemption leaves no terminal status: counted only as a failure kind.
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
	text.should.contain(`controller_run_failures_total{kind="missing_ref"} 1`);
	text.should.contain(`controller_run_failures_total{kind="preempted"} 1`);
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
