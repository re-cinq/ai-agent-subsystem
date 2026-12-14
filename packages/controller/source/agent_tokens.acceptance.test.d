module agent_tokens_acceptance_test;

version (unittest):

import std.algorithm.iteration : splitter;
import std.conv : to;
import std.string : indexOf, strip;

import fluent.asserts;

import agentcore.core.types : Phase;
import agentcore.crds.agent : Agent;
import agentcore.reconcile.reconcile : ActionKind, Decision;
import agentcore.reconcile.reconcile_driver : ReconcileEffect;
import metrics : renderMetrics, resetMetrics;
import runmetrics : recordRunEffect;

private struct TokenSample
{
	string[string] labels;
	double value;
}

private string[string] parseLabels(string text)
{
	string[string] labels;
	size_t i = 0;
	while (i < text.length)
	{
		while (i < text.length && (text[i] == ',' || text[i] == ' '))
			i++;
		if (i >= text.length)
			break;
		const eq = text[i .. $].indexOf('=');
		if (eq < 0)
			break;
		const key = text[i .. i + eq].strip;
		i += eq + 1;
		while (i < text.length && text[i] == ' ')
			i++;
		if (i >= text.length || text[i] != '"')
			break;
		i++;
		string val;
		while (i < text.length && text[i] != '"')
		{
			if (text[i] == '\\' && i + 1 < text.length)
				i++;
			val ~= text[i];
			i++;
		}
		if (i < text.length && text[i] == '"')
			i++;
		labels[key] = val;
	}
	return labels;
}

private TokenSample[] parseAgentTokenSamples(string metricsText)
{
	TokenSample[] samples;
	enum prefix = "agent_tokens_total{";
	foreach (rawLine; metricsText.splitter('\n'))
	{
		const line = rawLine.strip;
		if (line.length <= prefix.length || line[0 .. prefix.length] != prefix)
			continue;
		const closeBrace = line.indexOf('}');
		if (closeBrace < cast(ptrdiff_t) prefix.length)
			continue;
		const labelText = line[prefix.length .. closeBrace];
		const valueText = line[closeBrace + 1 .. $].strip;
		if (valueText.length == 0)
			continue;
		samples ~= TokenSample(parseLabels(labelText), valueText.to!double);
	}
	return samples;
}

private string labelOrEmpty(const string[string] labels, string key)
{
	if (auto value = key in labels)
		return *value;
	return "";
}

private void assertTokenSeries(const TokenSample[] samples, string model, string direction, double expected)
{
	size_t matches = 0;
	double total = 0;
	foreach (sample; samples)
	{
		if (labelOrEmpty(sample.labels, "model") == model
			&& labelOrEmpty(sample.labels, "direction") == direction)
		{
			sample.labels.length.should.equal(3);
			(("reasoning" in sample.labels) !is null).should.equal(true);
			total += sample.value;
			matches++;
		}
	}
	matches.should.equal(1);
	total.should.be.approximately(expected, 1e-9);
}

unittest // Claude CLI final usage report on pod completion records agent_tokens_total and accumulates across runs
{
	resetMetrics();
	Agent agent;
	agent.metadata.name = "run-1";
	agent.metadata.creationTimestamp = "2026-10-09T10:00:00Z";
	agent.status.startedAt = "2026-10-09T10:00:05Z";

	// Supervisor wraps each CLI line in {"source":...,"event":...}. Both assistant and result carry usage;
	// only the final result usage report is counted so tokens are not double-counted.
	enum assistantLine = `{"source":{"agent":"run-1","station":"stn","pod":"run-1-pod","namespace":"ai-agents"},`
		~ `"event":{"type":"assistant","message":{"model":"claude-haiku-5-5","role":"assistant",`
		~ `"content":[{"type":"text","text":"ok"}],"usage":{"input_tokens":2,`
		~ `"cache_creation_input_tokens":16747,"cache_read_input_tokens":0,"output_tokens":4}}}}`;
	enum resultLine = `{"source":{"agent":"run-1","station":"stn","pod":"run-1-pod","namespace":"ai-agents"},`
		~ `"event":{"type":"result","subtype":"success","is_error":false,"num_turns":1,"result":"ok",`
		~ `"session_id":"b24fab10-b990-4fbe-b1b3-cd7df6fa98ec",`
		~ `"usage":{"input_tokens":2,"cache_creation_input_tokens":16747,"cache_read_input_tokens":0,`
		~ `"output_tokens":4,"output_tokens_details":{"thinking_tokens":0}},`
		~ `"modelUsage":{"claude-haiku-5-5":{"inputTokens":2,"outputTokens":4,"cacheReadInputTokens":0,`
		~ `"cacheCreationInputTokens":16747,"thinkingTokens":0,"canonicalModel":"claude-haiku-5-5"}}}}`;
	enum sessionLine = `{"source":{"agent":"run-1","station":"stn","pod":"run-1-pod","namespace":"ai-agents"},`
		~ `"event":{"kind":"session","sessionId":"b24fab10-b990-4fbe-b1b3-cd7df6fa98ec"}}`;
	enum output = assistantLine ~ "\n" ~ resultLine ~ "\n" ~ sessionLine;

	recordRunEffect(agent, ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.succeeded, 0, "", output)),
		"2026-10-09T10:01:05Z");

	const firstText = renderMetrics();
	firstText.should.contain("# TYPE agent_tokens_total counter");
	const firstSamples = parseAgentTokenSamples(firstText);
	assertTokenSeries(firstSamples, "claude-haiku-5-5", "in", 2);
	assertTokenSeries(firstSamples, "claude-haiku-5-5", "out", 4);
	assertTokenSeries(firstSamples, "claude-haiku-5-5", "cache_write", 16747);

	// A second completed run increments the same counter series.
	recordRunEffect(agent, ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.succeeded, 0, "", output)),
		"2026-10-09T10:02:05Z");

	const secondSamples = parseAgentTokenSamples(renderMetrics());
	assertTokenSeries(secondSamples, "claude-haiku-5-5", "in", 4);
	assertTokenSeries(secondSamples, "claude-haiku-5-5", "out", 8);
	assertTokenSeries(secondSamples, "claude-haiku-5-5", "cache_write", 33494);
}

unittest // bare CLI result event (batch run) records all four directions including cache_read
{
	resetMetrics();
	Agent agent;
	agent.metadata.name = "batch-run-1";
	agent.metadata.creationTimestamp = "2026-10-09T10:00:00Z";
	agent.status.startedAt = "2026-10-09T10:00:05Z";

	enum output = `{"type":"system","subtype":"init","session_id":"s1","model":"claude-sonnet-4-6"}` ~ "\n"
		~ `{"type":"result","subtype":"success","is_error":false,"num_turns":1,"result":"ok","session_id":"s1",`
		~ `"usage":{"input_tokens":18,"output_tokens":7,"cache_read_input_tokens":320,"cache_creation_input_tokens":50},`
		~ `"modelUsage":{"claude-sonnet-4-6":{"inputTokens":18,"outputTokens":7,`
		~ `"cacheReadInputTokens":320,"cacheCreationInputTokens":50}}}`;

	recordRunEffect(agent, ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.succeeded, 0, "", output)),
		"2026-10-09T10:01:05Z");

	const text = renderMetrics();
	text.should.contain("# TYPE agent_tokens_total counter");
	const samples = parseAgentTokenSamples(text);
	assertTokenSeries(samples, "claude-sonnet-4-6", "in", 18);
	assertTokenSeries(samples, "claude-sonnet-4-6", "out", 7);
	assertTokenSeries(samples, "claude-sonnet-4-6", "cache_read", 320);
	assertTokenSeries(samples, "claude-sonnet-4-6", "cache_write", 50);
}

unittest // Gemini CLI final result usage report records agent_tokens_total per model, while non-usage reconciles emit none
{
	resetMetrics();
	Agent agent;
	agent.metadata.name = "gemini-run-1";
	agent.metadata.creationTimestamp = "2026-10-09T10:00:00Z";
	agent.status.startedAt = "2026-10-09T10:00:05Z";

	recordRunEffect(agent, ReconcileEffect(true, "", Decision(ActionKind.startRun, Phase.running)),
		"2026-10-09T10:00:05Z");
	recordRunEffect(agent, ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.succeeded, 0, "", "ok")),
		"2026-10-09T10:00:15Z");
	parseAgentTokenSamples(renderMetrics()).length.should.equal(0);

	enum output = `{"type":"init","timestamp":"2026-10-16T09:01:15.013Z","session_id":"4bda0deb","model":"gemini-3.5-flash-lite"}`
		~ "\n"
		~ `{"type":"result","timestamp":"2026-10-16T09:01:17.051Z","status":"success","stats":{"total_tokens":10885,`
		~ `"input_tokens":10535,"output_tokens":1,"cached":0,"input":10535,"duration_ms":2039,"tool_calls":0,`
		~ `"models":{"gemini-3.5-flash-lite":{"total_tokens":10885,"input_tokens":10535,"output_tokens":1,`
		~ `"cached":0,"input":10535}}}}`;

	recordRunEffect(agent, ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.succeeded, 0, "", output)),
		"2026-10-09T10:01:05Z");

	const text = renderMetrics();
	text.should.contain("# TYPE agent_tokens_total counter");
	const samples = parseAgentTokenSamples(text);
	assertTokenSeries(samples, "gemini-3.5-flash-lite", "in", 10535);
	assertTokenSeries(samples, "gemini-3.5-flash-lite", "out", 1);
}

unittest // negative, fractional-negative and non-numeric token counts in a result report never move the counter
{
	resetMetrics();
	Agent agent;
	agent.metadata.name = "hostile-run-1";
	agent.metadata.creationTimestamp = "2026-10-09T10:00:00Z";
	agent.status.startedAt = "2026-10-09T10:00:05Z";

	enum output = `{"type":"result","subtype":"success","is_error":false,"num_turns":1,"result":"ok",`
		~ `"modelUsage":{"claude-haiku-5-5":{"inputTokens":-500,"outputTokens":"12",`
		~ `"cacheReadInputTokens":-0.5,"cacheCreationInputTokens":null}}}`;

	recordRunEffect(agent, ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.succeeded, 0, "", output)),
		"2026-10-09T10:01:05Z");

	parseAgentTokenSamples(renderMetrics()).length.should.equal(0);
}

unittest // a usage report on a line that is not the final result is not counted
{
	resetMetrics();
	Agent agent;
	agent.metadata.name = "not-result-run-1";
	agent.metadata.creationTimestamp = "2026-10-09T10:00:00Z";
	agent.status.startedAt = "2026-10-09T10:00:05Z";

	enum output = `{"source":{"agent":"not-result-run-1"},"event":{"type":"assistant",`
		~ `"modelUsage":{"claude-haiku-5-5":{"inputTokens":9,"outputTokens":9}}}}` ~ "\n"
		~ `{"type":"turn.progress","stats":{"models":{"gemini-3.5-flash-lite":{"input_tokens":9,"output_tokens":9}}}}`
		~ "\n" ~ `{"modelUsage":{"claude-haiku-5-5":{"inputTokens":9,"outputTokens":9}}}`;

	recordRunEffect(agent, ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.succeeded, 0, "", output)),
		"2026-10-09T10:01:05Z");

	parseAgentTokenSamples(renderMetrics()).length.should.equal(0);
}

unittest // a model name carrying quotes and backslashes cannot forge labels in the exposition text
{
	resetMetrics();
	Agent agent;
	agent.metadata.name = "label-run-1";
	agent.metadata.creationTimestamp = "2026-10-09T10:00:00Z";
	agent.status.startedAt = "2026-10-09T10:00:05Z";

	enum output = `{"type":"result","subtype":"success","modelUsage":{"evil\",direction=\"out\\":{"inputTokens":3}}}`;

	recordRunEffect(agent, ReconcileEffect(false, "", Decision(ActionKind.complete, Phase.succeeded, 0, "", output)),
		"2026-10-09T10:01:05Z");

	const text = renderMetrics();
	text.should.contain(`agent_tokens_total{model="evil\",direction=\"out\\",reasoning="none",direction="in"} 3`);
	assertTokenSeries(parseAgentTokenSamples(text), `evil",direction="out\`, "in", 3);
}
