module agentcore.vendors.claude.agent;

import std.algorithm.iteration : filter;
import std.algorithm.searching : countUntil;
import std.array : array;
import std.conv : to;

import agentcore.vendors.base.agent : Agent, AgentProviderSwitch, ConversationArgs, StdinSession;
import agentcore.crds.agent_definition_spec : AgentDefinitionSpec;
import agentcore.crds.enums : PermissionMode, McpTransport;
import agentcore.crds.mcp_server : McpServer, headerCredentials, stdioLaunch;
import agentcore.kube.bundle : claudeSettingsPath;
import agentcore.core.env : anthropicFoundryApiKeyHeaderKey, anthropicFoundryApiKeyKey, anthropicFoundryBaseUrlKey,
	defaultModel, foundryProvider;

/// Claude Code CLI adapter: maps the recipe to `claude --print --output-format
/// stream-json …`. `bypass` permission mode skips the permission prompts; `auto`
/// passes the recipe's allow/deny tool lists through. A realtime session keeps one
/// process and feeds it user turns as `stream-json` lines on stdin.
final class ClaudeAgent : Agent, StdinSession, AgentProviderSwitch
{
	/// Un-hide the interface's no-conversation convenience overload, which this
	/// class's own `command` would otherwise shadow.
	alias command = Agent.command;

	override string name() const @safe
	{
		return "claude";
	}

	string[] providerSecrets() const @safe
	{
		return [anthropicFoundryBaseUrlKey, anthropicFoundryApiKeyKey];
	}

	/// Read by the model catalog's probe only: the Claude CLI itself sends a Foundry key in `x-api-key`.
	string keyHeaderSecret() const @safe
	{
		return anthropicFoundryApiKeyHeaderKey;
	}

	string vendorKey() const @safe
	{
		return "ANTHROPIC_API_KEY";
	}

	string[string] providerEnv(string provider) const @safe
	{
		return provider == foundryProvider ? ["CLAUDE_CODE_USE_FOUNDRY": "1"] : null;
	}

	override string[] pinConversationArgs(string conversationId) const @safe
	{
		return conversationId.length ? ["--session-id", conversationId] : [];
	}

	override string stateDir() const @safe
	{
		return ".claude/projects";
	}

	override string[] command(in AgentDefinitionSpec recipe, string renderedPrompt,
		in ConversationArgs conv) const @safe
	{
		return flags(recipe, conv) ~ ["--", renderedPrompt];
	}

	/// Drops `--resume <id>` and the `--fork-session` that goes with it. Only the flags
	/// are searched: what follows the `--` terminator is the prompt.
	override string[] freshCommand(const string[] argv) const @safe
	{
		const terminator = argv.countUntil("--");
		const flags = terminator < 0 ? argv : argv[0 .. terminator];
		const resume = flags.countUntil("--resume");
		if (resume < 0 || resume + 1 >= flags.length)
			return argv.dup;
		string[] fresh = argv[0 .. resume].dup;
		fresh ~= flags[resume + 2 .. $].filter!(flag => flag != "--fork-session").array;
		fresh ~= argv[flags.length .. $];
		return fresh;
	}

	override string[] sessionCommand(in AgentDefinitionSpec recipe, in ConversationArgs conv) const @safe
	{
		return flags(recipe, conv) ~ ["--input-format", "stream-json"];
	}

	override string userTurn(string prompt) const @trusted
	{
		import vibe.data.json : Json;

		auto message = Json(["role": Json("user"),
			"content": Json([Json(["type": Json("text"), "text": Json(prompt)])])]);
		return Json(["type": Json("user"), "message": message]).toString();
	}

	/// Every argument but the prompt: the model, tools, MCP, settings, turn limit and
	/// conversation wiring.
	private string[] flags(in AgentDefinitionSpec recipe, in ConversationArgs conv) const @safe
	{
		string[] cmd = [
			"claude",
			"--print",
			"--verbose",
			"--output-format", "stream-json",
			"--model", recipe.model.length ? recipe.model : defaultModel,
		];

		if (recipe.permissionMode == PermissionMode.bypass)
			cmd ~= "--dangerously-skip-permissions";
		else
			foreach (tool; recipe.allowedTools)
				cmd ~= ["--allowedTools", tool];

		// disallowedTools is enforced in EVERY permission mode: bypass only skips
		// the interactive prompts, it must not silently re-enable an explicitly
		// denied tool (e.g. mcp__tools__create_ticket, which the seeded
		// agent recipe denies to keep a live-MCP pod from spawning more tasks).
		foreach (tool; recipe.disallowedTools)
			cmd ~= ["--disallowedTools", tool];

		// Live MCP tools: the pod cwd is `/`, so Claude's project-dir auto-load
		// never fires — the recipe's mcp_servers are passed explicitly (and
		// --strict-mcp-config ignores any ambient config). The auth header value is
		// a `${ENV}` reference Claude expands from the pod environment, where the
		// controller injects the resolved headers_secret (see runEnv) — the token
		// never rides in argv.
		const mcpConfig = mcpConfigJson(recipe.resources.mcpServers);
		if (mcpConfig.length)
			cmd ~= ["--mcp-config", mcpConfig, "--strict-mcp-config"];

		// ClaudeSetup seeds this file before optional registry settings and hooks are staged.
		cmd ~= ["--settings", claudeSettingsPath];

		if (recipe.maxTurns > 0)
			cmd ~= ["--max-turns", recipe.maxTurns.to!string];

		// Continue a previous run. Claude takes this as a flag before the `--`
		// terminator; the restored transcript is staged under stateDir by the init.
		// Both go BEFORE the `--` terminator: anything after it is the prompt.
		if (conv.resume.length)
			cmd ~= ["--resume", conv.resume];
		// Resuming one id while saving as ANOTHER is a fork, and the CLI refuses the
		// pair without saying so: `--session-id can only be used with --continue or
		// --resume if --fork-session is also specified`. It exits non-zero before the
		// agent runs, so every resumed round FAILED rather than merely losing its
		// history. Forking is the whole point here — each round leaves the run it
		// continued intact so an author can rewind to it — so declare it.
		if (conv.resume.length && conv.pin.length)
			cmd ~= "--fork-session";
		cmd ~= pinConversationArgs(conv.pin);
		return cmd;
	}
}

/// Render the recipe's `mcp_servers` into Claude Code's `--mcp-config` JSON
/// (`{"mcpServers":{name:{type,url,headers…}}}`). Empty when the recipe declares
/// none. Each http/sse header's value is a `${ENV}` placeholder Claude expands at runtime.
private string mcpConfigJson(in McpServer[] servers) @safe
{
	import std.json : JSONValue, JSONOptions;

	if (!servers.length)
		return "";

	JSONValue[string] byName;
	foreach (server; servers)
	{
		JSONValue[string] entry;
		final switch (server.transport) with (McpTransport)
		{
		case http:
			entry["type"] = "http";
			entry["url"] = server.url;
			break;
		case sse:
			entry["type"] = "sse";
			entry["url"] = server.url;
			break;
		case stdio:
			const argv = stdioLaunch(server);
			entry["type"] = "stdio";
			entry["command"] = argv[0];
			if (argv.length > 1)
				entry["args"] = JSONValue(argv[1 .. $]);
			break;
		}
		JSONValue[string] headers;
		foreach (header; headerCredentials(server))
			headers[header.name] = JSONValue("${" ~ header.envVar ~ "}");
		if (headers.length)
			entry["headers"] = JSONValue(headers);
		byName[server.name] = JSONValue(entry);
	}
	JSONValue root;
	root["mcpServers"] = JSONValue(byName);
	// doNotEscapeSlashes keeps URLs readable (https://… not https:\/\/…); both are
	// valid JSON, but the unescaped form is what operators expect to see in pod args.
	return root.toString(JSONOptions.doNotEscapeSlashes);
}

version (unittest) import fluent.asserts;

@safe unittest
{
	AgentDefinitionSpec recipe;
	recipe.model = "claude-sonnet-4-6";
	recipe.permissionMode = PermissionMode.auto_;
	recipe.allowedTools = ["Read", "Edit"];
	recipe.disallowedTools = ["Bash(rm *)"];
	recipe.maxTurns = 40;

	const cmd = (new ClaudeAgent).command(recipe, "Fix it");
	cmd[0].should.equal("claude");
	cmd.should.contain("claude-sonnet-4-6");
	cmd.should.contain("--allowedTools");
	cmd.should.contain("Read");
	cmd.should.contain("Edit");
	cmd.should.contain("--disallowedTools");
	cmd.should.contain("Bash(rm *)");
	cmd.should.contain("--max-turns");
	cmd.should.contain("40");
	cmd.should.not.contain("--dangerously-skip-permissions");
	cmd[$ - 2].should.equal("--");
	cmd[$ - 1].should.equal("Fix it");
}

@safe unittest
{
	// Defaults: permissionMode is auto (allow/deny enforced, no bypass), empty model -> default.
	AgentDefinitionSpec recipe;
	const cmd = (new ClaudeAgent).command(recipe, "p");
	cmd.should.not.contain("--dangerously-skip-permissions");
	cmd.should.contain(defaultModel);
	cmd.should.not.contain("--allowedTools");
}

@safe unittest
{
	// Explicit bypass skips the permission prompts.
	AgentDefinitionSpec recipe;
	recipe.permissionMode = PermissionMode.bypass;
	(new ClaudeAgent).command(recipe, "p").should.contain("--dangerously-skip-permissions");
}

@safe unittest
{
	// Every run points --settings at the staged base settings.json (the init stages
	// the org session hooks + recipe skills into $HOME/.claude).
	import std.algorithm.searching : countUntil;

	AgentDefinitionSpec recipe;
	const cmd = (new ClaudeAgent).command(recipe, "p");
	cmd.should.contain("--settings");
	cmd[cmd.countUntil("--settings") + 1].should.equal("/agent/.claude/settings.json");
}

@safe unittest
{
	// disallowedTools is honored under bypass too — bypass only drops the prompts.
	AgentDefinitionSpec recipe;
	recipe.permissionMode = PermissionMode.bypass;
	recipe.disallowedTools = ["mcp__tools__create_ticket"];

	const cmd = (new ClaudeAgent).command(recipe, "p");
	cmd.should.contain("--dangerously-skip-permissions");
	cmd.should.contain("--disallowedTools");
	cmd.should.contain("mcp__tools__create_ticket");
}

@safe unittest
{
	// An http mcp_servers entry renders --mcp-config with a ${ENV} auth header
	// (token stays out of argv) plus --strict-mcp-config.
	import std.algorithm : countUntil;

	AgentDefinitionSpec recipe;
	recipe.resources.mcpServers = [
		McpServer("tools", McpTransport.http, "", null, "https://tools-mcp.example/mcp", "tools-mcp-auth")
	];

	const cmd = (new ClaudeAgent).command(recipe, "p");
	cmd.should.contain("--mcp-config");
	cmd.should.contain("--strict-mcp-config");

	const json = cmd[cmd.countUntil("--mcp-config") + 1];
	json.should.contain(`"type":"http"`);
	json.should.contain(`"url":"https://tools-mcp.example/mcp"`);
	json.should.contain(`"Authorization":"${TOOLS_MCP_AUTH}"`);
	json.should.not.contain("tools-mcp-auth"); // raw secret key never appears
}

@safe unittest
{
	// No mcp_servers -> no --mcp-config.
	AgentDefinitionSpec recipe;
	(new ClaudeAgent).command(recipe, "p").should.not.contain("--mcp-config");
}

@safe unittest
{
	// Continuing a run adds --resume BEFORE the prompt terminator, so the prompt is
	// still the trailing positional the CLI expects.
	AgentDefinitionSpec recipe;
	const cmd = (new ClaudeAgent).command(recipe, "next turn", ConversationArgs("sess-1", ""));
	cmd[$ - 4 .. $].should.equal(["--resume", "sess-1", "--", "next turn"]);
}

@safe unittest
{
	// A fresh run mentions no conversation at all.
	AgentDefinitionSpec recipe;
	(new ClaudeAgent).command(recipe, "p", ConversationArgs.init).should.not.contain("--resume");
	(new ClaudeAgent).command(recipe, "p").should.not.contain("--resume");
}

@safe unittest
{
	// State is a directory under $HOME, snapshotted whole.
	(new ClaudeAgent).stateDir.should.equal(".claude/projects");
}

@safe unittest
{
	// The caller can pin the id, so it knows the conversation before the run and
	// never has to parse it back out of the stream.
	(new ClaudeAgent).pinConversationArgs("11111111-2222-3333-4444-555555555555")
		.should.equal(["--session-id", "11111111-2222-3333-4444-555555555555"]);
	(new ClaudeAgent).pinConversationArgs("").should.equal(cast(string[])[]);
}

@safe unittest
{
	// A fork resumes one id and saves as another, and BOTH must sit before the `--`
	// terminator: anything after it is the prompt, so an appended flag would silently
	// become part of the text the agent is asked to work on.
	AgentDefinitionSpec recipe;
	const cmd = (new ClaudeAgent).command(recipe, "next turn",
		ConversationArgs("prev-1", "new-2"));

	cmd[$ - 2 .. $].should.equal(["--", "next turn"]);
	const flags = cmd[0 .. $ - 2];
	flags.should.contain("--resume");
	flags.should.contain("prev-1");
	flags.should.contain("--session-id");
	flags.should.contain("new-2");
	// Without this the CLI rejects the pair outright and the round fails before the
	// agent ever starts.
	flags.should.contain("--fork-session");
}

@safe unittest
{
	// A fresh run that still saves: pin without resume.
	AgentDefinitionSpec recipe;
	const cmd = (new ClaudeAgent).command(recipe, "p", ConversationArgs("", "new-2"));
	cmd.should.not.contain("--resume");
	cmd.should.contain("--session-id");
	// Nothing to fork FROM, and the CLI rejects --fork-session without a resume.
	cmd.should.not.contain("--fork-session");
}

@safe unittest // a fresh claude session reads stream-json turns on stdin, pins its id, and carries no prompt
{
	AgentDefinitionSpec recipe;
	recipe.model = "claude-sonnet-4-6";
	const cmd = (new ClaudeAgent).sessionCommand(recipe, ConversationArgs("", "uid-1"));

	cmd[$ - 4 .. $].should.equal(["--session-id", "uid-1", "--input-format", "stream-json"]);
	cmd.should.not.contain("--");
}

@safe unittest // a resumed claude session continues the same id without forking
{
	const cmd = (new ClaudeAgent).sessionCommand(AgentDefinitionSpec.init, ConversationArgs("sess-1", ""));

	cmd[$ - 4 .. $].should.equal(["--resume", "sess-1", "--input-format", "stream-json"]);
	cmd.should.not.contain("--fork-session");
}

unittest // a claude user turn is a stream-json user message whose text survives quotes and newlines
{
	import vibe.data.json : parseJsonString;

	const line = (new ClaudeAgent).userTurn("say \"hi\"\nthen stop");

	parseJsonString(line).should.equal(parseJsonString(
		`{"type":"user","message":{"role":"user","content":[{"type":"text","text":"say \"hi\"\nthen stop"}]}}`));
	import std.algorithm.searching : canFind;

	line.canFind('\n').should.equal(false);
}

@safe unittest
{
	// Without its resume, a resuming argv is the argv of a run that continues nothing,
	// fork or not, for a one-shot command and for a session.
	AgentDefinitionSpec recipe;
	recipe.model = "claude-sonnet-4-6";
	recipe.maxTurns = 3;
	const claude = new ClaudeAgent;
	foreach (pin; ["", "new-2"])
	{
		claude.freshCommand(claude.command(recipe, "next turn", ConversationArgs("prev-1", pin)))
			.should.equal(claude.command(recipe, "next turn", ConversationArgs("", pin)));
		claude.freshCommand(claude.sessionCommand(recipe, ConversationArgs("prev-1", pin)))
			.should.equal(claude.sessionCommand(recipe, ConversationArgs("", pin)));
	}
}

@safe unittest
{
	// A prompt that reads like the flags is left alone, and so is an argv that
	// resumes nothing.
	AgentDefinitionSpec recipe;
	const claude = new ClaudeAgent;
	foreach (prompt; ["--resume", "--fork-session"])
		claude.freshCommand(claude.command(recipe, prompt, ConversationArgs("prev-1", "new-2")))
			.should.equal(claude.command(recipe, prompt, ConversationArgs("", "new-2")));
	const fresh = claude.command(recipe, "--fork-session", ConversationArgs("", "new-2"));
	claude.freshCommand(fresh).should.equal(fresh);
}
