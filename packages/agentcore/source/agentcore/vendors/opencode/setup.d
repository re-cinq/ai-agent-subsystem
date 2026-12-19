module agentcore.vendors.opencode.setup;

import agentcore.crds.mcp_server : McpServer;
import agentcore.kube.bundle : initializerPath, opencodeMcpSettingsPath;
import agentcore.vendors.base.setup : AgentSetup, McpSettings, TurnLimitSettings;
import agentcore.vendors.cliversion : latestCliVersion;
import agentcore.vendors.opencode.mcp : opencodeMcpJson;

/// Install the OpenCode CLI via its official installer, the newest release or the
/// `cliVersion` it is given (`--version`). It self-detects OS/arch,
/// downloads the matching release from GitHub, and drops `opencode` under
/// `~/.opencode/bin`; `pipefail` plus `curl -f` fail the step on a bad download
/// rather than piping an error page into the shell. Guarded by `command -v` so a
/// pre-baked CLI or an init-container retry is a no-op.
final class OpenCodeSetup : AgentSetup, McpSettings, TurnLimitSettings
{
	private string cliVersion;

	/// `cliVersion` is the release to install, `latest` for the newest.
	this(string cliVersion = latestCliVersion) @safe
	{
		this.cliVersion = cliVersion;
	}

	/// OpenCode has no flag for MCP servers; the init merges them into the `mcp` key of
	/// its global config. Emitted with no servers too, so the file never keeps a server
	/// whose secret this run no longer injects.
	override string[][] mcpSteps(in McpServer[] servers) const @safe
	{
		return [[initializerPath, "mcp-settings", opencodeMcpSettingsPath, "mcp", opencodeMcpJson(servers)]];
	}

	/// `build` is the agent `opencode run` uses, and on its last step it answers without tools.
	override string[][] turnLimitSteps(int maxTurns) const @safe
	{
		import std.conv : to;

		if (maxTurns <= 0)
			return [];
		return [[initializerPath, "mcp-settings", opencodeMcpSettingsPath, "agent.build.steps", maxTurns.to!string]];
	}

	override string name() const @safe
	{
		return "opencode";
	}

	override string[] requires() const @safe
	{
		return ["bash", "curl", "tar"];
	}

	override string[][] installSteps() const @safe
	{
		const versionArgs = cliVersion == latestCliVersion ? "" : " -s -- --version " ~ cliVersion;
		return [[
			"bash", "-o", "pipefail", "-c",
			"command -v opencode >/dev/null 2>&1 || curl -fsSL https://opencode.ai/install | bash" ~ versionArgs,
		]];
	}
}

version (unittest) import fluent.asserts;
version (unittest) import std.algorithm.searching : canFind;
version (unittest) import std.conv : to;

@safe unittest
{
	auto opencode = new OpenCodeSetup;
	opencode.name.should.equal("opencode");
	opencode.requires.should.equal(["bash", "curl", "tar"]);

	auto steps = opencode.installSteps;
	steps.length.should.equal(1);
	steps[0][4].canFind("https://opencode.ai/install").should.equal(true);
	steps[0][4].canFind("command -v opencode").should.equal(true);
}

@safe unittest
{
	(new OpenCodeSetup).mcpSteps(null)
		.should.equal([[initializerPath, "mcp-settings", "/agent/.config/opencode/opencode.json", "mcp", "{}"]]);
}

@safe unittest // the latest version installs with the plain installer pipe
{
	(new OpenCodeSetup("latest")).installSteps.should.equal([[
		"bash", "-o", "pipefail", "-c",
		"command -v opencode >/dev/null 2>&1 || curl -fsSL https://opencode.ai/install | bash",
	]]);
}

@safe unittest // version 1.0.180 passes the installer --version 1.0.180
{
	import std.algorithm.searching : endsWith;

	(new OpenCodeSetup("1.0.180")).installSteps[0][4].endsWith("| bash -s -- --version 1.0.180")
		.should.equal(true);
}

unittest // running the 1.0.180 step hands the downloaded installer the arguments --version 1.0.180
{
	import std.conv : octal;
	import std.file : mkdirRecurse, readText, rmdirRecurse, setAttributes, symlink, tempDir, write;
	import std.path : buildPath;
	import std.process : Config, execute;

	import agentcore.core.exec : findExecutable;

	const root = buildPath(tempDir, "agentcore-opencode-setup-version");
	const bin = buildPath(root, "bin");
	const argsFile = buildPath(root, "installer-args");
	mkdirRecurse(bin);
	scope (exit)
		rmdirRecurse(root);
	foreach (tool; ["bash", "sh"])
		symlink(findExecutable(tool), buildPath(bin, tool));
	const curl = buildPath(bin, "curl");
	write(curl, "#!/bin/sh\necho 'echo \"$@\" > " ~ argsFile ~ "'\n");
	setAttributes(curl, octal!755);

	const result = execute((new OpenCodeSetup("1.0.180")).installSteps[0],
		["HOME": root, "PATH": bin], Config.newEnv);

	[result.status.to!string, readText(argsFile)].should.equal(["0", "--version 1.0.180\n"]);
}
