module agentcore.output.usage;

import std.algorithm.iteration : filter, map, splitter;
import std.algorithm.searching : countUntil;
import std.array : array;

import vibe.data.json : Json, parseJsonString;

version (unittest) import fluent.asserts;

/// Tokens one model used in a run, as the agent CLI's final usage report gives them.
struct ModelTokens
{
	string model;
	double input = 0;
	double output = 0;
	double cacheRead = 0;
	double cacheWrite = 0;
}

/// A model's list-price cost in a run, as the agent CLI's usage report gives it.
struct ModelCost
{
	string model;
	double usd = 0;
}

/// The usage reports in a run's output: Claude's `result` event with `usage`,
/// `total_cost_usd` or `modelUsage`, Gemini's `result` with `stats`, and Codex's
/// `turn.completed` with `usage`, and Pi's `agent_end` unless it will retry. A line is either
/// the bare event (a batch run) or the supervisor's `{"source":…,"event":…}` envelope around
/// it; any other line is skipped.
Json[] usageReports(string output)
{
	return output.splitter('\n').map!eventOf.filter!isUsageReport.array;
}

/// True when a run's output holds a usage report.
bool hasUsageReport(string output)
{
	return usageReports(output).length > 0;
}

/// The last usage report in a run's output; undefined when there is none. Claude's
/// final `result` already sums the whole session, so an earlier report must not count again.
Json finalUsageReport(string output)
{
	auto reports = usageReports(output);
	return reports.length ? reports[$ - 1] : Json.undefined;
}

/// Tokens per model from the final Claude (`modelUsage`), Gemini (`stats.models`) or Pi
/// (`agent_end` assistant messages) usage report in `output`. Codex names no model in its
/// report, so it gives none.
ModelTokens[] tokensByModel(string output)
{
	auto report = finalUsageReport(output);
	return modelTokens(field(report, "modelUsage"),
		["inputTokens", "outputTokens", "cacheReadInputTokens", "cacheCreationInputTokens"])
		~ modelTokens(field(field(report, "stats"), "models"), ["input_tokens", "output_tokens", "cached", ""])
		~ piModelTokens(field(report, "messages"));
}

/// Cost per model from the `modelUsage.<model>.costUSD` of Claude's final usage report in
/// `output`, or from the summed `usage.cost.total` of each model's assistant messages in Pi's
/// `agent_end`. A model that reports no numeric cost gives none, and a Pi model with any
/// assistant message lacking one gives none: unknown is not zero, and a partial sum understates.
ModelCost[] costByModel(string output)
{
	auto report = finalUsageReport(output);
	return claudeModelCosts(field(report, "modelUsage")) ~ piModelCosts(field(report, "messages"));
}

/// The field `key` of a JSON object; undefined when `object` is not an object or lacks it.
Json field(Json object, string key)
{
	if (object.type != Json.Type.object)
		return Json.undefined;
	auto value = key in object;
	return value is null ? Json.undefined : *value;
}

private bool isNumber(Json value)
{
	return value.type == Json.Type.int_ || value.type == Json.Type.float_;
}

/// A JSON number as a double; 0 for anything else.
double number(Json value)
{
	switch (value.type)
	{
	case Json.Type.int_:
		return value.get!long;
	case Json.Type.float_:
		return value.get!double;
	default:
		return 0;
	}
}

private Json eventOf(string line)
{
	Json parsed;
	try
		parsed = parseJsonString(line);
	catch (Exception)
		return Json.undefined;
	auto event = field(parsed, "event");
	return event.type == Json.Type.object ? event : parsed;
}

private bool isUsageReport(Json event)
{
	const has = (string key) => field(event, key).type != Json.Type.undefined;
	switch (field(event, "type").opt!string(""))
	{
	case "result":
		return has("usage") || has("total_cost_usd") || has("modelUsage") || has("stats");
	case "turn.completed":
		return has("usage");
	case "agent_end":
		return !field(event, "willRetry").opt!bool(false);
	default:
		return false;
	}
}

/// `keys` name the input, output, cache-read and cache-write counts; an empty key is a
/// count the CLI does not report.
private ModelTokens[] modelTokens(Json models, string[4] keys)
{
	if (models.type != Json.Type.object)
		return [];
	ModelTokens[] tokens;
	foreach (string model, usage; models)
	{
		const count = (string key) => key.length ? number(field(usage, key)) : 0;
		tokens ~= ModelTokens(model, count(keys[0]), count(keys[1]), count(keys[2]), count(keys[3]));
	}
	return tokens;
}

private ModelCost[] claudeModelCosts(Json models)
{
	if (models.type != Json.Type.object)
		return [];
	ModelCost[] costs;
	foreach (string model, usage; models)
		costs ~= isNumber(field(usage, "costUSD")) ? [ModelCost(model, number(field(usage, "costUSD")))] : [];
	return costs;
}

/// A Pi assistant message's model and its `usage` object.
private struct ModelUsage
{
	string model;
	Json usage;
}

/// The assistant messages of Pi's `agent_end` that carry usage, in order; any other message is skipped.
private ModelUsage[] assistantUsages(Json messages)
{
	if (messages.type != Json.Type.array)
		return [];
	ModelUsage[] usages;
	foreach (message; messages)
	{
		auto usage = field(message, "usage");
		if (field(message, "role").opt!string("") == "assistant" && usage.type == Json.Type.object)
			usages ~= ModelUsage(field(message, "model").opt!string(""), usage);
	}
	return usages;
}

/// The entry for `model` in `entries`, appended when it is the model's first appearance.
private ref Entry entryFor(Entry)(ref Entry[] entries, string model)
{
	auto position = entries.map!(each => each.model).countUntil(model);
	if (position < 0)
	{
		entries ~= Entry(model);
		position = entries.length - 1;
	}
	return entries[position];
}

/// One entry per model among Pi's assistant messages, in order of first appearance,
/// summing that model's counts.
private ModelTokens[] piModelTokens(Json messages)
{
	ModelTokens[] tokens;
	foreach (assistant; assistantUsages(messages))
	{
		auto usage = assistant.usage;
		auto entry = &tokens.entryFor(assistant.model);
		entry.input += number(field(usage, "input"));
		entry.output += number(field(usage, "output"));
		entry.cacheRead += number(field(usage, "cacheRead"));
		entry.cacheWrite += number(field(usage, "cacheWrite"));
	}
	return tokens;
}

private ModelCost[] piModelCosts(Json messages)
{
	ModelCost[] costs;
	bool[string] unpriced;
	foreach (assistant; assistantUsages(messages))
	{
		auto total = field(field(assistant.usage, "cost"), "total");
		if (!isNumber(total))
			unpriced[assistant.model] = true;
		costs.entryFor(assistant.model).usd += number(total);
	}
	return costs.filter!(cost => cost.model !in unpriced).array;
}

unittest // a Claude result, bare or in its envelope, gives each model's four counts
{
	const result = `{"type":"result","modelUsage":{"m1":{"inputTokens":2,"outputTokens":4,`
		~ `"cacheReadInputTokens":900,"cacheCreationInputTokens":40}}}`;

	tokensByModel(result).should.equal([ModelTokens("m1", 2, 4, 900, 40)]);
	tokensByModel(`{"source":{"agent":"a"},"event":` ~ result ~ "}").should.equal([ModelTokens("m1", 2, 4, 900, 40)]);
}

unittest // a Gemini result gives input, output and cached counts, and no cache writes
{
	const result = `{"type":"result","stats":{"models":{"g1":{"input_tokens":10535,"output_tokens":1,"cached":7}}}}`;

	tokensByModel(result).should.equal([ModelTokens("g1", 10_535, 1, 7, 0)]);
}

unittest // an assistant event, a non-JSON line and a Codex turn give no model tokens
{
	const output = `{"type":"assistant","message":{"usage":{"input_tokens":5}}}` ~ "\nnot json\n"
		~ `{"type":"turn.completed","usage":{"input_tokens":7742,"output_tokens":5}}`;

	tokensByModel(output).length.should.equal(0);
}

unittest // Claude, Gemini and Codex final events are usage reports; init, empty and non-JSON lines are not
{
	const output = `{"type":"system","subtype":"init"}` ~ "\n\nnot json\n"
		~ `{"source":{},"event":{"type":"result","total_cost_usd":0.002}}` ~ "\n"
		~ `{"type":"result","stats":{"total_tokens":3}}` ~ "\n"
		~ `{"type":"turn.completed","usage":{"input_tokens":1}}` ~ "\n"
		~ `{"type":"turn.completed"}`;

	usageReports(output).length.should.equal(3);
}

unittest // each model's reported costUSD, bare or in its envelope, is its cost; a model without one gives none
{
	const output = `{"source":{},"event":{"type":"result","modelUsage":{"m1":{"costUSD":0.25},"m2":{"inputTokens":3},`
		~ `"m3":{"costUSD":"free"}}}}`;

	costByModel(output).should.equal([ModelCost("m1", 0.25)]);
}

unittest // only the final usage report counts: an earlier result in the output gives no tokens and no cost
{
	const output = `{"type":"result","modelUsage":{"m1":{"inputTokens":100,"costUSD":100}}}` ~ "\n"
		~ `{"type":"assistant","message":{}}` ~ "\n"
		~ `{"type":"result","modelUsage":{"m1":{"inputTokens":2,"costUSD":0.25}}}`;

	tokensByModel(output).should.equal([ModelTokens("m1", 2)]);
	costByModel(output).should.equal([ModelCost("m1", 0.25)]);
}

unittest // non-numeric counts read as 0
{
	const result = `{"type":"result","modelUsage":{"m1":{"inputTokens":"lots","outputTokens":null,`
		~ `"cacheReadInputTokens":1.5}}}`;

	tokensByModel(result).should.equal([ModelTokens("m1", 0, 0, 1.5, 0)]);
}

unittest // a recorded pi run gives its model's input, output and cache counts from agent_end
{
	tokensByModel(import("events/pi-cli.jsonl")).should.equal([ModelTokens("gpt-6-luna", 1152, 5, 0, 0)]);
}

unittest // a recorded pi run gives its model's cost from agent_end
{
	costByModel(import("events/pi-cli.jsonl")).should.equal([ModelCost("gpt-6-luna", 0.00011770000000000001)]);
}

unittest // two pi assistant messages of one model sum their tokens and cost, and a model without a numeric cost gives no cost
{
	const output = `{"type":"agent_end","messages":[`
		~ `{"role":"assistant","model":"m1","usage":{"input":10,"output":1,"cacheRead":0,"cacheWrite":0,"cost":{"total":0.5}}},`
		~ `{"role":"assistant","model":"m1","usage":{"input":20,"output":2,"cacheRead":3,"cacheWrite":0,"cost":{"total":0.25}}},`
		~ `{"role":"assistant","model":"m2","usage":{"input":5}}]}`;

	tokensByModel(output).should.equal([ModelTokens("m1", 30, 3, 3, 0), ModelTokens("m2", 5, 0, 0, 0)]);
	costByModel(output).should.equal([ModelCost("m1", 0.75)]);
}
