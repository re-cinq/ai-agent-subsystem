module agentcore.tools.turn_limit_tool;

import agentcore.kube.bundle : initializerPath;
import agentcore.tools.initcontext : InitContext;
import agentcore.tools.tool : Tool;
import agentcore.vendors.base.setup : AgentSetup, TurnLimitSettings;

/// Hand the recipe's `max_turns` to a vendor CLI that reads the cap from a settings file
/// rather than its argv.
final class TurnLimitTool : Tool
{
	private const AgentSetup setup;

	this(const AgentSetup setup) @safe
	{
		this.setup = setup;
	}

	override string name() const @safe
	{
		return "turn-limit";
	}

	override string[] requires() const @safe
	{
		return [initializerPath];
	}

	/// Only a vendor that implements `TurnLimitSettings` gets steps.
	override string[][] steps(in InitContext ctx) const @safe
	{
		auto settings = cast(const TurnLimitSettings) setup;
		return settings is null ? [] : settings.turnLimitSteps(ctx.maxTurns);
	}
}

version (unittest)
{
	import fluent.asserts;
	import agentcore.kube.bundle : geminiMcpSettingsPath, opencodeMcpSettingsPath;
	import agentcore.vendors.select : agentSetupForModel;

	private string[][] stepsFor(string model, int maxTurns)
	{
		InitContext ctx;
		ctx.model = model;
		ctx.maxTurns = maxTurns;
		return (new TurnLimitTool(agentSetupForModel(model))).steps(ctx);
	}
}

unittest // gemini with 40 turns writes model.maxSessionTurns 40, with 0 writes -1 to clear a restored cap
{
	stepsFor("gemini-3.1-pro-preview", 40).should.equal([
		[initializerPath, "mcp-settings", geminiMcpSettingsPath, "model.maxSessionTurns", "40"],
	]);
	stepsFor("gemini-3.1-pro-preview", 0).should.equal([
		[initializerPath, "mcp-settings", geminiMcpSettingsPath, "model.maxSessionTurns", "-1"],
	]);
}

unittest // opencode with 40 turns writes agent.build.steps 40, with 0 nothing; claude writes nothing
{
	stepsFor("opencode/anthropic/claude-sonnet-4-6", 40).should.equal([
		[initializerPath, "mcp-settings", opencodeMcpSettingsPath, "agent.build.steps", "40"],
	]);
	stepsFor("opencode/anthropic/claude-sonnet-4-6", 0).length.should.equal(0);
	stepsFor("claude-sonnet-4-6", 40).length.should.equal(0);
}
