module agentcore.output.usage;

import std.algorithm.iteration : splitter;

import vibe.data.json : Json, parseJsonString;

version (unittest) import fluent.asserts;

/// True when a run's pod `log` holds a usage report: Claude's `result` event with
/// `usage` or `total_cost_usd`, Codex's `turn.completed` with `usage`, or Gemini's
/// `result` with `stats`. Lines are the supervisor's `{"source":…,"event":…}`
/// envelopes; anything else — stderr diagnostics, a truncation marker — is skipped.
bool hasUsageReport(string log)
{
	foreach (line; log.splitter('\n'))
		if (lineHasUsage(line))
			return true;
	return false;
}

private bool lineHasUsage(string line)
{
	try
	{
		const envelope = parseJsonString(line);
		if (envelope.type != Json.Type.object)
			return false;
		const eventPtr = "event" in envelope;
		if (eventPtr is null || eventPtr.type != Json.Type.object)
			return false;
		const event = *eventPtr;
		const typePtr = "type" in event;
		const type = typePtr !is null && typePtr.type == Json.Type.string ? typePtr.get!string : "";
		switch (type)
		{
		case "result":
			return ("usage" in event) !is null || ("total_cost_usd" in event) !is null || ("stats" in event) !is null;
		case "turn.completed":
			return ("usage" in event) !is null;
		default:
			return false;
		}
	}
	catch (Exception)
		return false;
}

unittest // a Claude result event carrying usage and cost is a usage report
{
	hasUsageReport(`{"source":{},"event":{"type":"result","total_cost_usd":0.002,"usage":{"output_tokens":5}}}`)
		.should.equal(true);
}

unittest // Codex turn.completed with usage and Gemini result with stats are usage reports
{
	hasUsageReport(`{"source":{},"event":{"type":"turn.completed","usage":{"input_tokens":1}}}`).should.equal(true);
	hasUsageReport(`{"source":{},"event":{"type":"result","stats":{"total_tokens":3}}}`).should.equal(true);
}

unittest // an init-only log, an empty log and a non-JSON line hold no usage report
{
	hasUsageReport(`{"source":{},"event":{"type":"system","subtype":"init"}}` ~ "\nnot json\n").should.equal(false);
	hasUsageReport("").should.equal(false);
}
