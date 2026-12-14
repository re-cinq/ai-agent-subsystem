module agent_cost_usd_total_acceptance_test;

version (unittest)
{
	import fluent.asserts;

	import agentcore.core.types : Phase;
	import agentcore.crds.agent : Agent;
	import agentcore.reconcile.reconcile : ActionKind, Decision;
	import agentcore.reconcile.reconcile_driver : ReconcileEffect;
	import metrics : renderMetrics, resetMetrics;
	import runmetrics : recordRunEffect;

	private Agent completedRun(string name)
	{
		Agent agent;
		agent.metadata.name = name;
		agent.metadata.creationTimestamp = "2026-10-09T10:00:00Z";
		agent.status.startedAt = "2026-10-09T10:00:05Z";
		return agent;
	}
}

unittest // completed runs with CLI usage reports record agent_cost_usd_total per model and accumulate across runs
{
	resetMetrics();

	const run1Output =
		`{"type":"system","subtype":"init","session_id":"s-1","model":"claude-haiku-5-5"}` ~ "\n"
		~ `{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"ok"}]}}` ~ "\n"
		~ `{"type":"result","subtype":"success","is_error":false,"duration_ms":2000,"num_turns":1,"result":"ok","session_id":"s-1","total_cost_usd":0.375,"usage":{"input_tokens":2,"output_tokens":4},"modelUsage":{"claude-haiku-5-5":{"inputTokens":2,"outputTokens":4,"cacheReadInputTokens":0,"cacheCreationInputTokens":0,"costUSD":0.25,"costBasis":"list"},"claude-sonnet-5-5":{"inputTokens":10,"outputTokens":20,"cacheReadInputTokens":0,"cacheCreationInputTokens":0,"costUSD":0.125,"costBasis":"list"}}}`;

	const run2Output =
		`{"type":"system","subtype":"init","session_id":"s-2","model":"claude-haiku-5-5"}` ~ "\n"
		~ `{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"ok"}]}}` ~ "\n"
		~ `{"type":"result","subtype":"success","is_error":false,"duration_ms":3000,"num_turns":1,"result":"ok","session_id":"s-2","total_cost_usd":0.5,"usage":{"input_tokens":5,"output_tokens":10},"modelUsage":{"claude-haiku-5-5":{"inputTokens":5,"outputTokens":10,"cacheReadInputTokens":0,"cacheCreationInputTokens":0,"costUSD":0.5,"costBasis":"list"}}}`;

	recordRunEffect(completedRun("run-1"),
		ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.succeeded, 0, "", run1Output)),
		"2026-10-09T10:01:00Z");
	recordRunEffect(completedRun("run-2"),
		ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.succeeded, 0, "", run2Output)),
		"2026-10-09T10:02:00Z");

	const text = renderMetrics();

	text.should.contain("# TYPE agent_cost_usd_total counter");
	text.should.contain(`agent_cost_usd_total{model="claude-haiku-5-5"} 0.75`);
	text.should.contain(`agent_cost_usd_total{model="claude-sonnet-5-5"} 0.125`);
}

unittest // completed runs with no cost reported record nothing for agent_cost_usd_total
{
	resetMetrics();

	const geminiOutput =
		`{"type":"init","timestamp":"2026-10-16T09:01:15.013Z","session_id":"g-1","model":"gemini-3.5-flash-lite"}` ~ "\n"
		~ `{"type":"message","timestamp":"2026-10-16T09:01:16.990Z","role":"assistant","content":"ok","delta":true}` ~ "\n"
		~ `{"type":"result","timestamp":"2026-10-16T09:01:17.051Z","status":"success","stats":{"total_tokens":10885,"input_tokens":10535,"output_tokens":1,"cached":0,"input":10535,"duration_ms":2039,"tool_calls":0,"models":{"gemini-3.5-flash-lite":{"total_tokens":10885,"input_tokens":10535,"output_tokens":1,"cached":0,"input":10535}}}}`;

	const codexOutput =
		`{"type":"thread.started","thread_id":"01a13b9c-2f41-7d30-b8e5-4c19a0d27e6b"}` ~ "\n"
		~ `{"type":"turn.started"}` ~ "\n"
		~ `{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"ok"}}` ~ "\n"
		~ `{"type":"turn.completed","usage":{"input_tokens":7742,"cached_input_tokens":6400,"output_tokens":5,"reasoning_output_tokens":0}}`;

	const claudeWithoutCostOutput =
		`{"type":"system","subtype":"init","session_id":"s-3","model":"claude-haiku-5-5"}` ~ "\n"
		~ `{"type":"result","subtype":"success","is_error":false,"duration_ms":1000,"num_turns":1,"result":"ok","session_id":"s-3","usage":{"input_tokens":2,"output_tokens":4},"modelUsage":{"claude-haiku-5-5":{"inputTokens":2,"outputTokens":4}}}`;

	recordRunEffect(completedRun("run-gemini"),
		ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.succeeded, 0, "", geminiOutput)),
		"2026-10-09T10:01:00Z");
	recordRunEffect(completedRun("run-codex"),
		ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.succeeded, 0, "", codexOutput)),
		"2026-10-09T10:02:00Z");
	recordRunEffect(completedRun("run-empty"),
		ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.succeeded, 0, "", "")),
		"2026-10-09T10:03:00Z");
	recordRunEffect(completedRun("run-no-cost"),
		ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.succeeded, 0, "", claudeWithoutCostOutput)),
		"2026-10-09T10:04:00Z");

	renderMetrics().should.not.contain("agent_cost_usd_total");
}

unittest // a model name from CLI output cannot inject lines into the /metrics exposition
{
	resetMetrics();

	const injectingOutput =
		`{"type":"result","subtype":"success","modelUsage":{"evil\"} 1\ninjected_metric{x=\"":{"costUSD":0.25,"costBasis":"list"}}}`;

	recordRunEffect(completedRun("run-inject"),
		ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.succeeded, 0, "", injectingOutput)),
		"2026-10-09T10:01:00Z");

	renderMetrics().should.not.contain("\ninjected_metric");
}

unittest // a negative costUSD is refused: a counter never decreases
{
	resetMetrics();

	const negativeOutput =
		`{"type":"result","subtype":"success","modelUsage":{"claude-haiku-5-5":{"costUSD":-5,"costBasis":"list"}}}`;

	recordRunEffect(completedRun("run-negative"),
		ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.succeeded, 0, "", negativeOutput)),
		"2026-10-09T10:01:00Z");

	renderMetrics().should.not.contain("agent_cost_usd_total{");
}

unittest // only the final usage report counts: an earlier result-shaped line in the output is not recorded
{
	resetMetrics();

	const spoofedOutput =
		`{"type":"result","subtype":"success","modelUsage":{"claude-haiku-5-5":{"costUSD":100,"costBasis":"list"}}}` ~ "\n"
		~ `{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"ok"}]}}` ~ "\n"
		~ `{"type":"result","subtype":"success","modelUsage":{"claude-haiku-5-5":{"costUSD":0.25,"costBasis":"list"}}}`;

	recordRunEffect(completedRun("run-spoofed"),
		ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.succeeded, 0, "", spoofedOutput)),
		"2026-10-09T10:01:00Z");

	renderMetrics().should.contain(`agent_cost_usd_total{model="claude-haiku-5-5"} 0.25` ~ "\n");
}
