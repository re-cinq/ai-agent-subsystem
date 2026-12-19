module agentcore.vendors.base.setup;

/// How to install one coding-agent CLI into the run pod — the Claude Code CLI, the
/// OpenAI Codex CLI, OpenCode, or any other. An implementation reports the
/// executables its installer needs on `PATH` and the argv steps that install the
/// CLI. Which provider a given run uses is decided upstream by `agentSetupForModel`,
/// keyed to the same routing that picks the agent adapter, so the installed CLI can
/// never drift from the adapter that will run it. New providers are added by
/// implementing this interface and registering it in `allAgentSetups` — the init
/// container's runner does not change.
interface AgentSetup
{
	/// Identifier, matching the agent adapter's name (e.g. "claude", "codex",
	/// "opencode").
	string name() const @safe;

	/// Executables the installer needs on `PATH`; the initializer installs any that
	/// are missing before running the steps.
	string[] requires() const @safe;

	/// The argv steps that install the CLI, in order. Each step is idempotent — it
	/// skips when the CLI is already present — so init-container retries and images
	/// that pre-bake the CLI (e.g. the integration-test mock) are no-ops.
	string[][] installSteps() const @safe;
}

/// How the init got a run's agent CLI into HOME, reported on the tool's
/// `installed` lifecycle event.
enum CliOrigin : string
{
	/// Already on PATH (an image that ships its own CLI): nothing was installed.
	present = "present",
	/// Copied from the pinned CLI baked into the agent image: no network fetch.
	baked = "baked",
	/// Fetched by the vendor's network installer.
	downloaded = "downloaded",
}

/// An `AgentSetup` that can say what it installed — where the CLI came from and
/// how to ask it for its version — so the init reports both on the tool's
/// `installed` lifecycle event. Optional: a setup that does not implement it
/// installs exactly as before and reports nothing.
interface CliReport
{
	/// Where this run's CLI comes from. The init reads it BEFORE the install steps
	/// run; afterwards the CLI is on PATH whatever its origin.
	CliOrigin origin() const;

	/// The argv that prints the installed CLI's version.
	string[] versionCommand() const @safe;
}

/// An `AgentSetup` whose CLI reads its model provider from a settings file rather
/// than its argv, so the init has to write it there when the cluster's
/// `AGENT_PROVIDER` names another provider. Optional: a vendor whose CLI takes the
/// provider from its environment alone does not implement it.
interface ProviderSettings
{
	/// The argv steps that point this vendor's CLI at the cluster's provider.
	string[][] providerSteps() const @safe;
}

/// An `AgentSetup` whose CLI reads a recipe's `mcp_servers` from a settings file
/// rather than its argv, so the init has to write them there before the agent starts.
/// Optional: a vendor whose adapter passes them on the command line (Claude's
/// `--mcp-config`) does not implement it.
interface McpSettings
{
	import agentcore.crds.mcp_server : McpServer;

	/// The argv steps that hand `servers` to this vendor's CLI — also when there are
	/// none, if a server left behind by a previous run would otherwise be read.
	string[][] mcpSteps(in McpServer[] servers) const @safe;
}

/// An `AgentSetup` whose CLI has no flag for the recipe's `max_turns`, so the init has to
/// write the cap into its settings before the agent starts. Optional: a vendor whose
/// adapter passes the cap on its command line does not implement it.
interface TurnLimitSettings
{
	/// The argv steps that cap this vendor's CLI at `maxTurns` turns (0 means no cap).
	string[][] turnLimitSteps(int maxTurns) const @safe;
}
