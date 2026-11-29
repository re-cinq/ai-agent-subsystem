module agentcore.vendors.opencode.agent;

import std.algorithm.searching : startsWith;

import agentcore.vendors.base.agent : Agent, ConversationArgs;
import agentcore.crds.agent_definition_spec : AgentDefinitionSpec;

/// OpenCode CLI adapter: `opencode run --format json …`. `--format json` emits the
/// raw JSON event stream the supervisor forwards to its sinks. OpenCode governs
/// tool access through its own permission model rather than per-tool flags, so the
/// recipe's allow/deny lists do not map to arguments here.
final class OpenCodeAgent : Agent
{
	/// Un-hide the interface's no-conversation convenience overload, which this
	/// class's own `command` would otherwise shadow.
	alias command = Agent.command;

	override string name() const @safe
	{
		return "opencode";
	}

	/// No continuity yet: opencode's resume syntax and state layout have not been
	/// verified against the real CLI, and guessing them would produce an adapter that
	/// silently starts fresh every run while claiming otherwise.
	override string[] pinConversationArgs(string) const @safe
	{
		return [];
	}

	override string stateDir() const @safe
	{
		return "";
	}

	/// Nothing is ever resumed, so there is nothing to take out.
	override string[] freshCommand(const string[] argv) const @safe
	{
		return argv.dup;
	}

	override string[] command(in AgentDefinitionSpec recipe, string renderedPrompt,
		in ConversationArgs conv) const @safe
	{
		string[] cmd = ["opencode", "run", "--format", "json"];
		const model = opencodeModel(recipe.model);
		if (model.length)
			cmd ~= ["--model", model];
		cmd ~= ["--", renderedPrompt];
		return cmd;
	}
}

/// The provider/model OpenCode's `--model` expects, recovered from the routing
/// id: `opencode/<provider>/<model>` yields `<provider>/<model>`, while a bare
/// `opencode` (the routing signal with no model) means "use OpenCode's default".
private string opencodeModel(string model) @safe pure
{
	enum prefix = "opencode/";
	if (model.startsWith(prefix))
		return model[prefix.length .. $];
	if (model == "opencode")
		return "";
	return model;
}

version (unittest) import fluent.asserts;

@safe unittest
{
	AgentDefinitionSpec recipe;
	recipe.model = "opencode/anthropic/claude-sonnet-4-6";
	const cmd = (new OpenCodeAgent).command(recipe, "Refactor");
	cmd[0 .. 4].should.equal(["opencode", "run", "--format", "json"]);
	cmd.should.contain("--model");
	cmd.should.contain("anthropic/claude-sonnet-4-6"); // the "opencode/" prefix is stripped
	cmd[$ - 2].should.equal("--"); // prompt fenced behind end-of-options
	cmd[$ - 1].should.equal("Refactor");
}

@safe unittest
{
	// A bare "opencode" routes to the adapter but passes no --model (OpenCode's default).
	AgentDefinitionSpec recipe;
	recipe.model = "opencode";
	const cmd = (new OpenCodeAgent).command(recipe, "p");
	cmd.should.not.contain("--model");
	cmd[$ - 1].should.equal("p");
}

@safe unittest
{
	// #136: a leading-dash prompt is data, not an opencode flag — the -- fence guarantees it.
	AgentDefinitionSpec recipe;
	recipe.model = "opencode";
	const cmd = (new OpenCodeAgent).command(recipe, "--help");
	cmd[$ - 2].should.equal("--");
	cmd[$ - 1].should.equal("--help");
}

@safe unittest
{
	// No verified continuity support: an empty stateDir is how an adapter says so,
	// rather than silently starting fresh while appearing to resume.
	(new OpenCodeAgent).stateDir.should.equal("");
}

@safe unittest
{
	// Nothing is resumed, so the fresh argv is the argv.
	(new OpenCodeAgent).freshCommand(["tool", "--resume", "x"]).should.equal(["tool", "--resume", "x"]);
}
