module agentcore.crds.agent_definition_spec;

import vibe.data.json : Json;

import agentcore.crds.schema;
import agentcore.crds.enums : BatchTimeoutAction, Execution, PermissionMode;
import agentcore.crds.agent_resources : AgentResources;
import agentcore.crds.delivery_spec : DeliverySpec;
import agentcore.crds.output_spec : OutputSpec;
import agentcore.core.vendor : Vendor, vendorOf;

struct BatchSpec
{
	@optional @Minimum(1) @Description("Minutes to wait for the batch result before onTimeout applies.")
	int timeoutMinutes = 1440;

	@optional @Description("fail marks the Agent Failed; fallback reruns the work as a CLI Job.")
	BatchTimeoutAction onTimeout = BatchTimeoutAction.fail;

	@optional @Minimum(1) @Description("Output token ceiling (max_tokens) for the batch request.")
	long maxTokens = 16_000;
}

struct RealtimeSpec
{
	@optional @Minimum(1) @Description("Minutes without a prompt or a running turn after which the session ends and its conversation is saved.")
	int idleTimeoutMinutes = 15;
}

@Description("The reusable recipe for a coding agent task.")
struct AgentDefinitionSpec
{
	@optional @Description("Human summary for operators.")
	string description;

	@optional @Description("Model id (e.g. claude-sonnet-4-6). If omitted, the runtime default is used.")
	string model;

	@optional @Description("Model id the run restarts on, once, when the agent CLI fails on model.")
	string modelFallback;

	@optional @Required @Description("Task template; {placeholder} tokens are filled from an Agent's parameters.")
	string prompt;

	@optional @wire("allowed_tools") string[] allowedTools;
	@optional @wire("disallowed_tools") string[] disallowedTools;
	@optional @wire("permission_mode") PermissionMode permissionMode = PermissionMode.auto_;
	@optional @wire("max_turns") @Minimum(1) int maxTurns;

	@optional Execution execution = Execution.interactive;
	@optional BatchSpec batch;
	@optional RealtimeSpec realtime;

	@optional AgentResources resources;
	@optional OutputSpec output;
	@optional DeliverySpec delivery;

	@optional @wire("tool_config") @PreserveUnknownFields @Description("Raw passthrough for tool-specific knobs.")
	Json toolConfig;
}

/// Why `spec` cannot run as a batch request, or "" when it can (or is interactive).
/// A batch request is a single model call, so anything that needs the CLI harness —
/// tools, turns, a workspace, MCP, skills, a resumed conversation, watched files or
/// the non-LLM exec runner — is rejected up front with the offending field named.
string batchViolation(const AgentDefinitionSpec spec) @safe
{
	if (spec.execution != Execution.batch)
		return "";
	import std.algorithm.searching : find;
	import std.typecons : tuple;

	const vendor = vendorOf(spec.model);
	const unsupported = [
		tuple("allowed_tools", spec.allowedTools.length > 0),
		tuple("disallowed_tools", spec.disallowedTools.length > 0),
		tuple("max_turns", spec.maxTurns > 0),
		tuple("resources.repos", spec.resources.repos.length > 0),
		tuple("resources.mcp_servers", spec.resources.mcpServers.length > 0),
		tuple("resources.skills", spec.resources.skills.length > 0),
		tuple("resources.conversation", spec.resources.conversation.id.length > 0),
		tuple("the exec model", vendor == Vendor.exec),
		tuple("opencode models", vendor == Vendor.opencode),
		tuple("pi models", vendor == Vendor.pi),
		tuple("output.watch", spec.output.watch.length > 0),
	].find!(rule => rule[1]);
	if (unsupported.length > 0)
		return "batch execution does not support " ~ unsupported[0][0];
	return "";
}

/// Why `spec` cannot run as a realtime session, or "" when it can (or is not realtime).
/// A realtime run resumes the session its Agent names in `resumeSession` and saves under
/// its own id, so a fixed `resources.conversation.id` or `pin` would fight both, and a
/// `modelFallback` does not apply.
string realtimeViolation(const AgentDefinitionSpec spec) @safe
{
	if (spec.execution != Execution.realtime)
		return "";
	if (spec.resources.conversation.id.length)
		return "realtime execution takes the conversation from the Agent's resumeSession, not resources.conversation.id";
	if (spec.resources.conversation.pin.length)
		return "realtime execution saves the conversation under its session id, not resources.conversation.pin";
	if (spec.modelFallback.length)
		return "modelFallback does not apply to realtime execution";
	return "";
}

version (unittest) import fluent.asserts;

@safe unittest
{
	AgentDefinitionSpec.init.permissionMode.should.equal(PermissionMode.auto_);
	static assert(isRequired!(AgentDefinitionSpec.prompt));
	static assert(jsonNameOf!(AgentDefinitionSpec.allowedTools) == "allowed_tools");
	static assert(jsonNameOf!(AgentDefinitionSpec.permissionMode) == "permission_mode");
	static assert(descriptionOf!(AgentDefinitionSpec.model).length > 0);
}

unittest // batch definition using an interactive-only field returns that field's reason
{
	import agentcore.crds.conversation_ref : ConversationRef;
	import agentcore.crds.mcp_server : McpServer;
	import agentcore.crds.output_watch : OutputWatch;
	import agentcore.crds.repo_ref : RepoRef;

	AgentDefinitionSpec batchSpec(void delegate(ref AgentDefinitionSpec) @safe change) @safe
	{
		AgentDefinitionSpec spec;
		spec.execution = Execution.batch;
		change(spec);
		return spec;
	}

	const cases = [
		batchSpec((ref s) { s.allowedTools = ["Read"]; }): "batch execution does not support allowed_tools",
		batchSpec((ref s) { s.disallowedTools = ["Bash"]; }): "batch execution does not support disallowed_tools",
		batchSpec((ref s) { s.maxTurns = 3; }): "batch execution does not support max_turns",
		batchSpec((ref s) { s.resources.repos = [RepoRef()]; }): "batch execution does not support resources.repos",
		batchSpec((ref s) { s.resources.mcpServers = [McpServer()]; }): "batch execution does not support resources.mcp_servers",
		batchSpec((ref s) { s.resources.skills = ["review"]; }): "batch execution does not support resources.skills",
		batchSpec((ref s) { s.resources.conversation = ConversationRef("", "c1"); }): "batch execution does not support resources.conversation",
		batchSpec((ref s) { s.model = "exec"; }): "batch execution does not support the exec model",
		batchSpec((ref s) { s.output.watch = [OutputWatch()]; }): "batch execution does not support output.watch",
	];
	foreach (spec, reason; cases)
		batchViolation(spec).should.equal(reason);
}

unittest // batch definition with only a model and prompt and an interactive definition with tools have no violation
{
	AgentDefinitionSpec batch;
	batch.execution = Execution.batch;
	batch.model = "claude-sonnet-4-6";
	batch.prompt = "p";
	AgentDefinitionSpec interactive;
	interactive.allowedTools = ["Read"];
	[batchViolation(batch), batchViolation(interactive)].should.equal(["", ""]);
}

unittest // batch definition with model EXEC returns the exec model reason
{
	AgentDefinitionSpec spec;
	spec.execution = Execution.batch;
	spec.model = "EXEC";
	batchViolation(spec).should.equal("batch execution does not support the exec model");
}

unittest // batch definition with an opencode model returns the opencode models reason
{
	AgentDefinitionSpec spec;
	spec.execution = Execution.batch;
	spec.model = "opencode/anthropic/claude-sonnet-4";
	batchViolation(spec).should.equal("batch execution does not support opencode models");
}

unittest // batch definitions with models gemini-3.1-flash-lite, gpt-5-mini, o4-mini and gpt-5-codex have no violation
{
	string violation(string model)
	{
		AgentDefinitionSpec spec;
		spec.execution = Execution.batch;
		spec.model = model;
		return batchViolation(spec);
	}

	[violation("gemini-3.1-flash-lite"), violation("gpt-5-mini"), violation("o4-mini"), violation("gpt-5-codex")]
		.should.equal(["", "", "", ""]);
}

unittest // batch definition with an output.schema has no violation
{
	import vibe.data.json : parseJsonString;

	AgentDefinitionSpec spec;
	spec.execution = Execution.batch;
	spec.output.schema = parseJsonString(`{"type":"object"}`);
	batchViolation(spec).should.equal("");
}

unittest // realtime definitions with a conversation id or pin return that field's reason
{
	import agentcore.crds.conversation_ref : ConversationRef;

	AgentDefinitionSpec withId;
	withId.execution = Execution.realtime;
	withId.resources.conversation = ConversationRef("https://conv.example", "c1");
	AgentDefinitionSpec withPin;
	withPin.execution = Execution.realtime;
	withPin.resources.conversation = ConversationRef("https://conv.example", "", "p1");

	[realtimeViolation(withId), realtimeViolation(withPin)].should.equal([
		"realtime execution takes the conversation from the Agent's resumeSession, not resources.conversation.id",
		"realtime execution saves the conversation under its session id, not resources.conversation.pin",
	]);
}

unittest // a realtime definition with only a conversation source and an interactive one with an id have no violation
{
	import agentcore.crds.conversation_ref : ConversationRef;

	AgentDefinitionSpec realtime;
	realtime.execution = Execution.realtime;
	realtime.resources.conversation = ConversationRef("https://conv.example");
	AgentDefinitionSpec interactive;
	interactive.resources.conversation = ConversationRef("https://conv.example", "c1");

	[realtimeViolation(realtime), realtimeViolation(interactive)].should.equal(["", ""]);
}

unittest // a realtime definition with a modelFallback returns the not-applicable reason, without one returns empty
{
	AgentDefinitionSpec withFallback;
	withFallback.execution = Execution.realtime;
	withFallback.modelFallback = "claude-haiku-4-5";
	AgentDefinitionSpec withoutFallback;
	withoutFallback.execution = Execution.realtime;

	[realtimeViolation(withFallback), realtimeViolation(withoutFallback)].should.equal([
		"modelFallback does not apply to realtime execution",
		"",
	]);
}

@safe unittest // realtime idles out after 15 minutes by default
{
	AgentDefinitionSpec.init.realtime.idleTimeoutMinutes.should.equal(15);
}
