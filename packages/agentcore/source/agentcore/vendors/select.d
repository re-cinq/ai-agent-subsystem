module agentcore.vendors.select;

public import agentcore.core.vendor : Vendor, vendorOf;

import agentcore.core.env : supportedProviders, unsupportedProviderMessage;
import std.algorithm.searching : canFind;
import std.array : empty;
import std.exception : enforce;

import agentcore.vendors.base.agent : Agent, AgentProviderSwitch;
import agentcore.kube.bundle : claudeStageSource;
import agentcore.vendors.base.setup : AgentSetup;
import agentcore.vendors.claude.agent : ClaudeAgent;
import agentcore.vendors.claude.setup : ClaudeSetup, claudeCliVersion, claudePackages;
import agentcore.vendors.codex.agent : CodexAgent;
import agentcore.vendors.cliversion : latestCliVersion;
import agentcore.vendors.codex.setup : CodexSetup, codexCliVersion, codexPackages;
import agentcore.vendors.exec.agent : ExecAgent;
import agentcore.vendors.exec.setup : ExecSetup;
import agentcore.vendors.gemini.agent : GeminiAgent;
import agentcore.vendors.gemini.setup : GeminiSetup, geminiCliVersion;
import agentcore.vendors.opencode.agent : OpenCodeAgent;
import agentcore.vendors.opencode.setup : OpenCodeSetup;
import agentcore.vendors.pi.agent : PiAgent;
import agentcore.vendors.pi.setup : PiSetup, piCliVersion, piPackages;

/// The environment `vendor`'s CLI needs for `provider`; empty for a vendor without the hook
/// or an empty `provider`. Throws for a `provider` outside `supportedProviders`.
string[string] validatedProviderEnv(const Agent vendor, string provider) @safe
{
	auto withProvider = cast(const AgentProviderSwitch) vendor;
	if (withProvider is null || provider.empty)
		return null;
	enforce(supportedProviders.canFind(provider), unsupportedProviderMessage(provider));
	return withProvider.providerEnv(provider);
}

/// Choose the agent adapter for a model id's vendor.
Agent agentForModel(string model) @safe
{
	final switch (vendorOf(model))
	{
	case Vendor.claude:
		return new ClaudeAgent;
	case Vendor.codex:
		return new CodexAgent;
	case Vendor.exec:
		return new ExecAgent;
	case Vendor.gemini:
		return new GeminiAgent;
	case Vendor.opencode:
		return new OpenCodeAgent;
	case Vendor.pi:
		return new PiAgent;
	}
}

/// Every agent-CLI installer, one per supported vendor. Registering a new vendor
/// here (and adding its adapter to `agentForModel`) is all it takes to install a
/// new agent.
AgentSetup[] allAgentSetups(string cliVersion = "") @safe
{
	return [
		cast(AgentSetup) new ClaudeSetup(claudeStageSource, claudePackages, orCompiled(cliVersion, claudeCliVersion)),
		new CodexSetup(codexPackages, orCompiled(cliVersion, codexCliVersion)),
		new ExecSetup,
		new GeminiSetup(orCompiled(cliVersion, geminiCliVersion)),
		new OpenCodeSetup(orCompiled(cliVersion, latestCliVersion)),
		new PiSetup(piPackages, orCompiled(cliVersion, piCliVersion)),
	];
}

/// The version asked for, or the vendor's compiled one when none was.
private string orCompiled(string requested, string compiled) @safe
{
	return requested.empty ? compiled : requested;
}

/// The installer whose name matches `name`, or null when none is registered.
AgentSetup agentSetupByName(string name, string cliVersion = "") @safe
{
	foreach (setup; allAgentSetups(cliVersion))
		if (setup.name == name)
			return setup;
	return null;
}

/// The installer for the CLI a run on `model` will use — keyed to the same
/// `vendorOf` classification that picks the adapter (each installer is named after its
/// vendor), so "install X" can never drift from "run X". An empty `cliVersion` is each
/// vendor's compiled one; exec installs no CLI and ignores it.
AgentSetup agentSetupForModel(string model, string cliVersion = "") @safe
{
	import std.conv : to;

	auto setup = agentSetupByName(vendorOf(model).to!string, cliVersion);
	return setup is null ? new ClaudeSetup : setup;
}

version (unittest) import fluent.asserts;

@safe unittest
{
	// Adapter routing.
	agentForModel("claude-sonnet-4-6").name.should.equal("claude");
	agentForModel("").name.should.equal("claude");
	agentForModel("something-weird").name.should.equal("claude");
	agentForModel("gpt-5-codex").name.should.equal("codex");
	agentForModel("gpt-4.1").name.should.equal("codex");
	agentForModel("o3-mini").name.should.equal("codex");
	agentForModel("opencode").name.should.equal("opencode");
	agentForModel("opencode/anthropic/claude-sonnet-4-6").name.should.equal("opencode");
	agentForModel("opencode/openai/gpt-4.1").name.should.equal("opencode"); // OpenCode wins over the gpt rule
	agentForModel("gemini-1.5-pro").name.should.equal("gemini");
	agentForModel("exec").name.should.equal("exec");
	agentForModel("EXEC").name.should.equal("exec");
	agentForModel("executive-model").name.should.equal("claude"); // exact match only, no substring
}

@safe unittest // pi and pi/ model ids, gpt and gemini ones included, run on the pi adapter
{
	import std.algorithm.iteration : map;
	import std.array : array;

	["pi", "pi/anthropic/claude-sonnet-4-6", "pi/openai/gpt-5", "PI/google/gemini-3.1-pro"]
		.map!(model => agentForModel(model).name).array.should.equal(["pi", "pi", "pi", "pi"]);
}

@safe unittest
{
	// Installer selection follows the same routing, so the installed CLI matches
	// the adapter that runs.
	agentSetupForModel("claude-sonnet-4-6").name.should.equal("claude");
	agentSetupForModel("").name.should.equal("claude");
	agentSetupForModel("gpt-5-codex").name.should.equal("codex");
	agentSetupForModel("o3-mini").name.should.equal("codex");
	agentSetupForModel("opencode/anthropic/claude-sonnet-4-6").name.should.equal("opencode");
	agentSetupForModel("gemini-2.0-flash").name.should.equal("gemini");

	agentSetupForModel("exec").name.should.equal("exec");

	allAgentSetups().length.should.equal(6);
	agentSetupByName("codex").name.should.equal("codex");
	agentSetupByName("gemini").name.should.equal("gemini");
	(agentSetupByName("nope") is null).should.equal(true);
}

@safe unittest // validatedProviderEnv returns CLAUDE_CODE_USE_FOUNDRY=1 for claude with provider foundry
{
	validatedProviderEnv(agentForModel("claude-sonnet-4-6"), "foundry").should.equal(["CLAUDE_CODE_USE_FOUNDRY": "1"]);
}

@safe unittest // validatedProviderEnv returns no environment for claude with an empty provider
{
	validatedProviderEnv(agentForModel("claude-sonnet-4-6"), "").length.should.equal(0);
}

@safe unittest // validatedProviderEnv returns no environment for codex with provider foundry
{
	validatedProviderEnv(agentForModel("gpt-5-codex"), "foundry").length.should.equal(0);
}

@safe unittest // validatedProviderEnv returns no environment for pi with provider foundry
{
	validatedProviderEnv(agentForModel("pi/anthropic/claude-sonnet-4-6"), "foundry").length.should.equal(0);
}

@safe unittest // validatedProviderEnv returns no environment for gemini, which has no provider hook, with provider foundry
{
	validatedProviderEnv(agentForModel("gemini-3.1-pro-preview"), "foundry").length.should.equal(0);
}

@safe unittest // validatedProviderEnv throws unsupported AGENT_PROVIDER 'bedrock' for claude with provider bedrock
{
	({ validatedProviderEnv(agentForModel("claude-sonnet-4-6"), "bedrock"); }).should.throwException!Exception
		.withMessage.equal("unsupported AGENT_PROVIDER 'bedrock' (supported: foundry)");
}

@safe unittest // validatedProviderEnv throws unsupported AGENT_PROVIDER 'bedrock' for pi with provider bedrock
{
	({ validatedProviderEnv(agentForModel("pi/anthropic/claude-sonnet-4-6"), "bedrock"); }).should.throwException!Exception
		.withMessage.equal("unsupported AGENT_PROVIDER 'bedrock' (supported: foundry)");
}

unittest // chart values and deploy/versions.yaml publish the claude, codex, gemini and pi pins
{
	import std.file : readText;
	import std.path : buildNormalizedPath, dirName;

	// The agent-subsystem-versions ConfigMap publishes the CLI each init installs.
	const deploy = buildNormalizedPath(dirName(__FILE_FULL_PATH__), "../../../../../deploy");
	const values = readText(buildNormalizedPath(deploy, "chart/values.yaml"));
	const versions = readText(buildNormalizedPath(deploy, "versions.yaml"));
	foreach (vendor, pin; ["claude": claudeCliVersion, "codex": codexCliVersion, "gemini": geminiCliVersion, "pi": piCliVersion])
	{
		values.canFind("\n  " ~ vendor ~ `: "` ~ pin ~ "\"\n").should.equal(true);
		versions.canFind("\n  " ~ vendor ~ `-cli: "` ~ pin ~ "\"\n").should.equal(true);
	}
}

@safe unittest // a version steers each vendor's install step: codex 0.142.5, gemini 0.61.0, claude 2.1.311
{
	import std.array : join;
	import std.algorithm.iteration : map;

	string script(string model, string cliVersion)
	{
		return agentSetupForModel(model, cliVersion).installSteps.map!(step => step.join(" ")).join("\n");
	}

	script("gpt-5-codex", "0.142.5").canFind("rust-v0.142.5").should.equal(true);
	script("gemini-3.1-pro-preview", "0.61.0").canFind("gemini-cli-0.61.0.tgz").should.equal(true);
	script("claude-sonnet-4-6", "2.1.311").canFind("claude-code-releases/2.1.311/").should.equal(true);
}

@safe unittest // an empty version keeps each vendor's compiled install steps
{
	const models = [
		"claude-sonnet-4-6", "gpt-5-codex", "gemini-3.1-pro-preview", "opencode", "pi/anthropic/claude-sonnet-4-6",
	];
	foreach (model; models)
		agentSetupForModel(model, "").installSteps.should.equal(agentSetupForModel(model).installSteps);
}

@safe unittest // a pi/ model installs the pi CLI, at the version asked for, never claude's
{
	import std.algorithm.iteration : map;
	import std.array : join;
	import std.conv : to;

	const model = "pi/anthropic/claude-sonnet-4-6";
	const script = agentSetupForModel(model, "1.9.0").installSteps.map!(step => step.join(" ")).join("\n");

	[agentSetupForModel(model).name, script.canFind("releases/download/v1.9.0/").to!string]
		.should.equal(["pi", "true"]);
}

@safe unittest // an exec run with a version still has no install steps
{
	agentSetupForModel("exec", "1.2.3").installSteps.length.should.equal(0);
}
