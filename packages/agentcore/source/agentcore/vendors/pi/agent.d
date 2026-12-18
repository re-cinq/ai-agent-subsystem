module agentcore.vendors.pi.agent;

import std.algorithm.searching : countUntil;
import std.array : join;

import agentcore.core.env : anthropicFoundryApiKeyKey, anthropicFoundryBaseUrlKey, azureOpenAiApiKeyHeaderKey,
	azureOpenAiApiKeyKey, azureOpenAiBaseUrlKey;
import agentcore.core.vendor : routedModel;
import agentcore.vendors.base.agent : Agent, AgentEnv, AgentProviderSwitch, ConversationArgs;
import agentcore.crds.agent_definition_spec : AgentDefinitionSpec;

/// Pi CLI adapter: `pi --mode json …` emits pi's JSONL event stream. `--approve` is
/// passed because a headless run cannot answer pi's project-trust prompt and the run
/// pod is the trust boundary.
///
/// The recipe maps as: the `pi/` model prefix is stripped; allowed/disallowed tools
/// become `--tools`/`--exclude-tools`; resume becomes `--session`, or `--fork` when a
/// pin is also set (pi refuses `--session` with `--session-id`; forking also leaves the
/// continued run intact). `permission_mode` has no pi equivalent: pi never asks for approval.
/// On a Foundry cluster (`AGENT_PROVIDER`) it is offered the Anthropic and Azure OpenAI Foundry entries.
final class PiAgent : Agent, AgentEnv, AgentProviderSwitch
{
	alias command = Agent.command;

	override string name() const @safe
	{
		return "pi";
	}

	/// `PI_OFFLINE` stops pi's startup requests to pi.dev (version check, model catalog), which the run pod's NetworkPolicy blocks anyway.
	override string[string] env() const @safe
	{
		return ["PI_OFFLINE": "1"];
	}

	string[] providerSecrets() const @safe
	{
		return [anthropicFoundryBaseUrlKey, anthropicFoundryApiKeyKey, azureOpenAiBaseUrlKey, azureOpenAiApiKeyKey];
	}

	/// Only the Azure OpenAI side takes a gateway header; Foundry's Claude key goes in x-api-key.
	string keyHeaderSecret() const @safe
	{
		return azureOpenAiApiKeyHeaderKey;
	}

	/// Empty: pi's own key depends on the model's provider segment, so a declared key stays a required secretKeyRef.
	string vendorKey() const @safe
	{
		return "";
	}

	/// Pi needs no env switch; the init's provider step writes `~/.pi/agent/models.json`.
	string[string] providerEnv(string provider) const @safe
	{
		return null;
	}

	/// Only the sessions folder, so a restored conversation carries no mcp.json, settings or auth.json.
	override string stateDir() const @safe
	{
		return ".pi/agent/sessions";
	}

	override string[] pinConversationArgs(string conversationId) const @safe
	{
		return conversationId.length ? ["--session-id", conversationId] : [];
	}

	override string[] command(in AgentDefinitionSpec recipe, string renderedPrompt,
		in ConversationArgs conv) const @safe
	{
		string[] cmd = ["pi", "--mode", "json", "--approve"];
		const model = routedModel(recipe.model, "pi");
		if (model.length)
			cmd ~= ["--model", model];
		if (recipe.allowedTools.length)
			cmd ~= ["--tools", recipe.allowedTools.join(",")];
		if (recipe.disallowedTools.length)
			cmd ~= ["--exclude-tools", recipe.disallowedTools.join(",")];
		if (conv.resume.length)
			cmd ~= [conv.pin.length ? "--fork" : "--session", conv.resume];
		cmd ~= pinConversationArgs(conv.pin);
		cmd ~= ["--", renderedPrompt];
		return cmd;
	}

	/// Drops the `--session`/`--fork <id>` pair `command` adds to continue a run; the pin stays.
	override string[] freshCommand(const string[] argv) const @safe
	{
		const fenceIndex = argv.countUntil("--");
		const optionEnd = fenceIndex < 0 ? argv.length : fenceIndex;
		const resumeIndex = argv[0 .. optionEnd].countUntil!(arg => arg == "--session" || arg == "--fork");
		if (resumeIndex < 0)
			return argv.dup;
		return argv[0 .. resumeIndex].dup ~ argv[resumeIndex + 2 .. $].dup;
	}
}

version (unittest) import fluent.asserts;

@safe unittest // pinned run on pi/anthropic/claude-sonnet-4-6 runs pi --mode json --approve with the prefix stripped, --session-id sess-1 and the prompt behind --
{
	AgentDefinitionSpec recipe;
	recipe.model = "pi/anthropic/claude-sonnet-4-6";
	(new PiAgent).command(recipe, "Refactor", ConversationArgs("", "sess-1")).should.equal(
		["pi", "--mode", "json", "--approve", "--model", "anthropic/claude-sonnet-4-6",
		"--session-id", "sess-1", "--", "Refactor"]);
}

@safe unittest // resumed run on pi/openai/gpt-5 with resume sess-0 opens that session with --session sess-0 before the prompt behind --
{
	AgentDefinitionSpec recipe;
	recipe.model = "pi/openai/gpt-5";
	(new PiAgent).command(recipe, "Next", ConversationArgs("sess-0", "")).should.equal(
		["pi", "--mode", "json", "--approve", "--model", "openai/gpt-5",
		"--session", "sess-0", "--", "Next"]);
}

@safe unittest // resume sess-0 with pin sess-1 forks sess-0 into sess-1 instead of the --session/--session-id pair pi refuses
{
	AgentDefinitionSpec recipe;
	recipe.model = "pi/anthropic/claude-sonnet-4-6";
	(new PiAgent).command(recipe, "Next", ConversationArgs("sess-0", "sess-1")).should.equal(
		["pi", "--mode", "json", "--approve", "--model", "anthropic/claude-sonnet-4-6",
		"--fork", "sess-0", "--session-id", "sess-1", "--", "Next"]);
}

@safe unittest // freshCommand drops --session sess-0 and --fork sess-0 but keeps the pin, leaves a resume-less argv alone and never touches a prompt of --session
{
	AgentDefinitionSpec recipe;
	recipe.model = "pi/anthropic/claude-sonnet-4-6";
	const pi = new PiAgent;
	const fresh = pi.command(recipe, "Task", ConversationArgs.init);
	pi.freshCommand(pi.command(recipe, "Task", ConversationArgs("sess-0", ""))).should.equal(fresh);
	pi.freshCommand(pi.command(recipe, "Task", ConversationArgs("sess-0", "sess-1"))).should.equal(
		pi.command(recipe, "Task", ConversationArgs("", "sess-1")));
	pi.freshCommand(fresh).should.equal(fresh);
	pi.freshCommand(pi.command(recipe, "--session", ConversationArgs("sess-0", ""))).should.equal(
		pi.command(recipe, "--session", ConversationArgs.init));
}

@safe unittest // pi keeps only its sessions folder .pi/agent/sessions as state, so a restore carries no config or credentials, and pins sess-1 with --session-id sess-1
{
	const pi = new PiAgent;
	([pi.stateDir] ~ pi.pinConversationArgs("sess-1")).should.equal(
		[".pi/agent/sessions", "--session-id", "sess-1"]);
}

@safe unittest // allowedTools read,grep,mcp__docs__search and disallowedTools bash become --tools read,grep,mcp__docs__search and --exclude-tools bash before the prompt behind --
{
	AgentDefinitionSpec recipe;
	recipe.model = "pi/anthropic/claude-sonnet-4-6";
	recipe.allowedTools = ["read", "grep", "mcp__docs__search"];
	recipe.disallowedTools = ["bash"];
	(new PiAgent).command(recipe, "Review", ConversationArgs.init).should.equal(
		["pi", "--mode", "json", "--approve", "--model", "anthropic/claude-sonnet-4-6",
		"--tools", "read,grep,mcp__docs__search", "--exclude-tools", "bash", "--", "Review"]);
}

@safe unittest // pi runs with PI_OFFLINE 1 so it makes no startup requests to pi.dev
{
	(new PiAgent).env.should.equal(["PI_OFFLINE": "1"]);
}
