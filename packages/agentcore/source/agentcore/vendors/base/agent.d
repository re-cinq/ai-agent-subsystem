module agentcore.vendors.base.agent;

import agentcore.crds.agent_definition_spec : AgentDefinitionSpec;

/// The conversation wiring for one run: continue `resume`, and save this run's own
/// state as `pin`. Both optional and independent — a fresh run that still saves has a
/// pin and no resume; a vendor whose CLI cannot pin ignores the latter.
struct ConversationArgs
{
	string resume;
	string pin;
}

/// A pluggable coding-agent CLI — Claude Code, OpenAI Codex, or any other.
/// An adapter maps the recipe (and the already-rendered prompt) to the argv to
/// spawn; the spawned process must emit newline-delimited JSON events on stdout,
/// which the supervisor streams to its output sinks. New providers are added by
/// implementing this interface — nothing else in the system changes.
interface Agent
{
	/// The adapter identifier (e.g. "claude", "codex").
	string name() const @safe;

	/// The argv to spawn for `recipe`, using `renderedPrompt` as the task prompt.
	/// `recipe.prompt` is a template, so the caller fills it first and passes the
	/// result here.
	///
	/// `conv.resume` continues a previous run; empty starts fresh. The ADAPTER
	/// decides where it belongs, because CLIs disagree structurally: Claude appends
	/// a `--resume <id>` flag before the prompt, while Codex makes it a subcommand
	/// (`codex exec resume <id> <prompt>`). An appendable "resume args" fragment
	/// could not express both, which is why the id is a parameter here.
	string[] command(in AgentDefinitionSpec recipe, string renderedPrompt,
		in ConversationArgs conv) const @safe;

	/// Directory under `$HOME` holding this CLI's conversation state, restored and
	/// snapshotted as a WHOLE. Empty means the adapter cannot continue a run.
	///
	/// A directory rather than a file path: Codex writes
	/// `.codex/sessions/<YYYY>/<MM>/<DD>/rollout-<timestamp>-<id>.jsonl`, so the
	/// location cannot be derived from the id alone. Snapshotting the directory also
	/// handles multi-file formats without the interface knowing any of them.
	string stateDir() const @safe;

	/// Argv that PINS this run's conversation id, so the caller knows it before the
	/// run rather than having to discover it afterwards.
	///
	/// Empty means the CLI assigns its own id: Claude accepts `--session-id <uuid>`,
	/// Codex does not — it only offers `resume`. A vendor with a state dir but no pin
	/// can resume in principle, but driving it needs the id read back out of the run,
	/// which nothing implements yet. Reporting that here keeps the gap explicit
	/// instead of silently starting fresh every round.
	string[] pinConversationArgs(string conversationId) const @safe;

	/// `argv`, as `command` built it, without its request to continue a conversation:
	/// what `command` builds for the same run with an empty `conv.resume`. `argv` itself
	/// when it continues nothing.
	///
	/// The supervisor runs this argv when the CLI could not resume: the restored state
	/// was written by another vendor's CLI, is unreadable, or is not there. Only the
	/// adapter knows where its CLI carries the resume, so only it can take it out.
	string[] freshCommand(const string[] argv) const @safe;

	/// Convenience for callers with no conversation to continue.
	final string[] command(in AgentDefinitionSpec recipe, string renderedPrompt) const @safe
	{
		return command(recipe, renderedPrompt, ConversationArgs.init);
	}
}

/// An `Agent` whose CLI needs environment variables the recipe does not carry. Optional:
/// a vendor with nothing to add does not implement it. These are DEFAULTS: a variable
/// of the same name in the recipe's `resources.env` replaces them.
interface AgentEnv
{
	/// Variable name to value, added to the agent container's env.
	string[string] env() const @safe;
}

/// An `Agent` whose CLI reads a credential under another name than the one definitions
/// conventionally give it. Optional. Each alias gets the same env entry (agent-secrets
/// key or literal) as the run's variable it names, unless the run already sets the alias.
interface AgentSecretAliases
{
	/// Alias env var name to the run env var name whose entry it copies.
	string[string] secretAliases() const @safe;
}

/// An `Agent` whose CLI can be pointed at another provider of its models (Microsoft
/// Foundry today) by entries of the agent-secrets Secret.
interface AgentProviderSwitch
{
	/// agent-secrets keys this CLI needs on another provider; each reaches the pod as
	/// an optional env var of the same name.
	string[] providerSecrets() const @safe;

	/// The agent-secrets key that names the HTTP header the provider's API key goes in, for a
	/// gateway that takes the key only in a header of its own. Optional in the pod like the
	/// provider secrets; unset, each caller keeps the header it sends by default.
	string keyHeaderSecret() const @safe;

	/// The vendor's own key, optional in the pod so a cluster on another provider need not hold it.
	string vendorKey() const @safe;

	/// Environment the CLI needs when `AGENT_PROVIDER` names `provider`. The supervisor sets
	/// it, not the controller: only the pod sees the Secret that holds `AGENT_PROVIDER`.
	string[string] providerEnv(string provider) const @safe;
}

/// An `Agent` whose CLI reaches its models another way than its own key when agent-secrets
/// holds the entries for it (gemini-cli on Vertex AI, with the pod's Google identity).
/// Optional. Unlike `AgentProviderSwitch`, it needs no `AGENT_PROVIDER`: the entries are the switch.
interface AgentOptionalSecrets
{
	/// agent-secrets keys the CLI reads; each reaches the pod as an optional env var of the same name.
	string[] optionalSecrets() const @safe;

	/// The vendor's own key, optional in the pod so a cluster that uses the other way need not hold it.
	string vendorKey() const @safe;
}

/// An `Agent` whose CLI holds one process for a whole realtime session, reading each user
/// turn as a line on stdin. Optional: a vendor without it runs one process per turn.
interface StdinSession
{
	/// Argv for the long-lived session: the CLI's usual flags, with no prompt.
	string[] sessionCommand(in AgentDefinitionSpec recipe, in ConversationArgs conv) const @safe;

	/// The stdin line, without its newline, that delivers `prompt` as a user turn.
	string userTurn(string prompt) const @safe;
}
