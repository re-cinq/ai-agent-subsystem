module agentcore.tools.toolselect;

import agentcore.tools.agent_tool : AgentTool;
import agentcore.tools.git_tool : GitTool;
import agentcore.tools.initcontext : InitContext;
import agentcore.tools.conversation_tool : ConversationTool;
import agentcore.tools.files_tool : FilesTool;
import agentcore.tools.hooks_tool : HooksTool;
import agentcore.tools.mcp_tool : McpTool;
import agentcore.tools.turn_limit_tool : TurnLimitTool;
import agentcore.tools.provider_tool : ProviderTool;
import agentcore.tools.skills_tool : SkillsTool;
import agentcore.tools.supervisor_tool : SupervisorTool;
import agentcore.tools.tool : Tool;
import agentcore.vendors.select : agentSetupForModel;

/// Every provisioning tool for this run, in execution order: stage the supervisor
/// into the bundle first, then git (get the code down) and the run's input files
/// before installing a CLI,
/// then the agent CLI the run's model routes to. Each decides for itself whether a
/// given run needs it (see `Tool.steps`); the agent CLI is selected from the model
/// so the installed CLI always matches the adapter that will run.
Tool[] allTools(in InitContext ctx) @safe
{
	Tool[] tools;
	tools ~= new SupervisorTool;
	tools ~= new GitTool;
	// Right after the clones, which `rm -rf` their destinations: an input file written
	// earlier could be deleted along with one.
	tools ~= new FilesTool;
	auto setup = agentSetupForModel(ctx.model, ctx.cliVersion);
	tools ~= new AgentTool(setup);
	// After git (so a repo's own .claude/skills is cloned) and the CLI: stage the
	// run's skills + base settings into HOME for claude to auto-load.
	tools ~= new SkillsTool;
	// Then the registry's hook bundle for the vendor the model routes to, after
	// skills so its vendor-native config wins over the flat settings.json.
	tools ~= new HooksTool(setup.name);
	// Then restore a previous run's state into the vendor's own state dir, after the
	// CLI is installed (so the directory it owns exists) and after skills, which write
	// elsewhere under the same $HOME.
	tools ~= new ConversationTool;
	// Last, the recipe's MCP servers for a vendor that reads them from a settings file:
	// written to a file of the subsystem's own, after everything else under $HOME.
	tools ~= new McpTool(setup);
	// Right after, for the same reason: a restored conversation can bring back a cap.
	tools ~= new TurnLimitTool(setup);
	// Last of all, the model provider in the vendor's config.toml: the hooks bundle
	// is unpacked by then, and it may bring a config.toml of its own.
	tools ~= new ProviderTool(setup);
	return tools;
}

version (unittest) import fluent.asserts;

@safe unittest
{
	InitContext ctx;
	ctx.model = "claude-sonnet-4-6";
	auto tools = allTools(ctx);
	tools.length.should.equal(10);
	tools[0].name.should.equal("supervisor");
	tools[1].name.should.equal("git");
	tools[2].name.should.equal("files");
	tools[3].name.should.equal("claude");
	tools[4].name.should.equal("skills");
	tools[5].name.should.equal("hooks");
	tools[6].name.should.equal("conversation");
	tools[7].name.should.equal("mcp");
	tools[8].name.should.equal("turn-limit");
	// Last: the model provider the agent CLI reads when it starts.
	tools[9].name.should.equal("provider");

	// The hook bundle is keyed to the same vendor the CLI install routes to.
	import std.algorithm.searching : canFind;

	InitContext withSource;
	withSource.model = "gpt-5-codex";
	withSource.skillsSource = "https://registry.example/skills";
	allTools(withSource)[5].steps(withSource)[0][2].canFind("/hooks/codex.tar.gz")
		.should.equal(true);

	// The agent tool follows the model's adapter routing.
	ctx.model = "gpt-5-codex";
	allTools(ctx)[3].name.should.equal("codex");
	ctx.model = "opencode";
	allTools(ctx)[3].name.should.equal("opencode");
}

@safe unittest // the last tool is "provider": codex gets CodexSetup's provider steps, claude gets none
{
	import agentcore.vendors.codex.setup : CodexSetup;

	InitContext codexCtx;
	codexCtx.model = "gpt-5-codex";
	auto codexLast = allTools(codexCtx)[$ - 1];
	codexLast.name.should.equal("provider");
	codexLast.steps(codexCtx).should.equal((new CodexSetup).providerSteps);

	InitContext claudeCtx;
	claudeCtx.model = "claude-sonnet-4-6";
	auto claudeLast = allTools(claudeCtx)[$ - 1];
	claudeLast.name.should.equal("provider");
	claudeLast.steps(claudeCtx).length.should.equal(0);
}

@safe unittest // a codex context with cliVersion 0.142.5 installs rust-v0.142.5
{
	import std.algorithm.searching : canFind;
	import std.array : join;

	InitContext ctx;
	ctx.model = "gpt-5-codex";
	ctx.cliVersion = "0.142.5";

	allTools(ctx)[3].steps(ctx)[0].join(" ").canFind("rust-v0.142.5").should.equal(true);
}
