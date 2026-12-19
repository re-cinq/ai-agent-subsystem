module agentcore.output.terminal;

import std.algorithm.comparison : among;
import std.algorithm.iteration : filter;
import std.range : empty, front, retro;

import vibe.data.json : Json, parseJsonString;

version (unittest)
{
	import fluent.asserts;

	import agentcore.output.test_recording : firstLineOfType;
}

/// The agent's terminal signal, derived from a single output line. `reached` is
/// true when the line is the provider's final event; `ok` is whether the run
/// finished successfully. The supervisor uses this so it can exit on the agent's
/// own "work done" signal rather than blocking on a process that may never exit
/// (some agent CLIs emit their result then leave a worker holding the process
/// open — every such run would otherwise burn the Job deadline and report Failed).
struct Terminal
{
	bool reached;
	bool ok;
}

/// Detect the agent's terminal event in `payload`. Claude's `stream-json` ends with
/// a single `{"type":"result","is_error":bool,...}`; Codex's `exec --json` ends its
/// turn with `{"type":"turn.completed",...}` on success or `{"type":"turn.failed",...}`
/// on an error; Gemini's `stream-json` ends with
/// `{"type":"result","status":"success"|"error",...}`; Pi's `--mode json` ends its run
/// with `{"type":"agent_end","messages":[…],"willRetry":false}`. Anything else is not
/// terminal. Never throws — it runs on the supervisor's nothrow output path, so a
/// malformed line is just "not terminal".
Terminal terminalFor(string provider, string payload) nothrow
{
	try
	{
		auto event = parseJsonString(payload);
		if (event.type != Json.Type.object)
			return Terminal.init;
		switch (provider)
		{
		case "codex":
			return codexTerminal(event);
		case "gemini":
			return geminiTerminal(event);
		case "pi":
			return piTerminal(event);
		default:
			return claudeTerminal(event);
		}
	}
	catch (Exception)
		return Terminal.init;
}

private Terminal claudeTerminal(Json event)
{
	if (strAt(event, "type") != "result")
		return Terminal.init;
	return Terminal(true, !boolAt(event, "is_error"));
}

private Terminal geminiTerminal(Json event)
{
	if (strAt(event, "type") != "result")
		return Terminal.init;
	return Terminal(true, strAt(event, "status") != "error");
}

private Terminal codexTerminal(Json event)
{
	const type = strAt(event, "type");
	if (type != "turn.completed" && type != "turn.failed")
		return Terminal.init;
	return Terminal(true, type == "turn.completed");
}

/// `pi --mode json` exits 0 even when the model errors, so the run's `agent_end` line
/// (skipped while `willRetry` promises another attempt) is the only failure signal: the
/// run failed when its last assistant message stopped with `error`, `aborted` or `length`,
/// or when no assistant message replied at all.
private Terminal piTerminal(Json event)
{
	if (strAt(event, "type") != "agent_end" || boolAt(event, "willRetry"))
		return Terminal.init;
	auto assistants = arrayAt(event, "messages").retro.filter!(message => strAt(message, "role") == "assistant");
	if (assistants.empty)
		return Terminal(true, false);
	return Terminal(true, !strAt(assistants.front, "stopReason").among("error", "aborted", "length"));
}

private string strAt(Json object, string key)
{
	if (object.type != Json.Type.object)
		return "";
	if (auto value = key in object)
		return value.type == Json.Type.string ? value.get!string : "";
	return "";
}

private Json[] arrayAt(Json object, string key)
{
	if (object.type != Json.Type.object)
		return null;
	if (auto value = key in object)
		return value.type == Json.Type.array ? value.get!(Json[]) : null;
	return null;
}

private bool boolAt(Json object, string key)
{
	if (object.type != Json.Type.object)
		return false;
	if (auto value = key in object)
		return value.type == Json.Type.bool_ && value.get!bool;
	return false;
}

unittest
{
	// Claude: a successful result is terminal and ok.
	terminalFor("claude", `{"type":"result","subtype":"success","is_error":false}`)
		.should.equal(Terminal(true, true));
	// Claude: a result with is_error is terminal but not ok.
	terminalFor("claude", `{"type":"result","subtype":"error_during_execution","is_error":true}`)
		.should.equal(Terminal(true, false));
	// Claude: a missing is_error defaults to success.
	terminalFor("claude", `{"type":"result"}`).should.equal(Terminal(true, true));
}

unittest
{
	// Claude: non-result events are not terminal.
	terminalFor("claude", `{"type":"assistant","message":{"content":[]}}`)
		.should.equal(Terminal(false, false));
	terminalFor("claude", `{"type":"system","subtype":"init"}`).should.equal(Terminal(false, false));
}

unittest
{
	// Codex: a completed turn is the terminal event (no distinct result event).
	terminalFor("codex", `{"type":"turn.completed","usage":{"input_tokens":1}}`)
		.should.equal(Terminal(true, true));
	// Codex: an item completion is not terminal.
	terminalFor("codex",
		`{"type":"item.completed","item":{"type":"agent_message","text":"done"}}`)
		.should.equal(Terminal(false, false));
}

unittest
{
	// A malformed or non-object line is never terminal.
	terminalFor("claude", "not json").should.equal(Terminal(false, false));
	terminalFor("claude", `"a string"`).should.equal(Terminal(false, false));
	terminalFor("claude", "").should.equal(Terminal(false, false));
}

unittest // gemini result with status error is terminal and not ok
{
	terminalFor("gemini", `{"type":"result","status":"error","error":{"type":"unknown","message":"quota"}}`)
		.should.equal(Terminal(true, false));
}

unittest // gemini success result is terminal and ok while its init and message lines are not terminal
{
	[terminalFor("gemini", `{"type":"init","session_id":"s","model":"gemini-3.1-flash-lite"}`),
		terminalFor("gemini", `{"type":"message","role":"assistant","content":"ok","delta":true}`),
		terminalFor("gemini", `{"type":"result","status":"success","stats":{}}`)]
		.should.equal([Terminal(false, false), Terminal(false, false), Terminal(true, true)]);
}

unittest // codex turn.failed is terminal and not ok
{
	terminalFor("codex", `{"type":"turn.failed","error":{"message":"unexpected status 401 Unauthorized"}}`)
		.should.equal(Terminal(true, false));
}

unittest // pi recorded error run's agent_end line is terminal and not ok
{
	terminalFor("pi", import("events/pi-cli-error.jsonl").firstLineOfType("agent_end"))
		.should.equal(Terminal(true, false));
}

unittest // pi recorded successful run's agent_end line is terminal and ok
{
	terminalFor("pi", import("events/pi-cli.jsonl").firstLineOfType("agent_end"))
		.should.equal(Terminal(true, true));
}

unittest // a pi agent_end with no assistant message is terminal and not ok
{
	terminalFor("pi", `{"type":"agent_end","messages":[{"role":"user","content":[]}],"willRetry":false}`)
		.should.equal(Terminal(true, false));
}
