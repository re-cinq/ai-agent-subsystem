module agentcore.core.vendor;

import std.algorithm.searching : startsWith, canFind;
import std.ascii : asciiLower = toLower;
import std.uni : toLower;

/// The vendor a model id belongs to — the single classification both the CLI adapter
/// routing and batch provider routing use, so the two cannot diverge. Rules are checked
/// in this order: the literal `exec` id is the non-LLM command runner (station recipes);
/// an exact `pi` or a `pi/…` prefix is Pi (so `gpt-pilot` stays Codex, and `pi/opencode/…`
/// is Pi, not OpenCode); an explicit `opencode` / `opencode/…` id is OpenCode (so
/// `opencode/openai/gpt-…` is not Codex); Gemini models are Gemini; the GPT / o-series /
/// codex family is Codex; Claude models and the empty or unrecognized case are Claude
/// (the system default).
enum Vendor
{
	claude,
	codex,
	exec,
	gemini,
	opencode,
	pi,
}

/// ditto
Vendor vendorOf(string model) @safe pure
{
	const m = model.toLower;
	if (m == "exec")
		return Vendor.exec;
	if (m == "pi" || m.startsWith("pi/"))
		return Vendor.pi;
	if (m.canFind("opencode"))
		return Vendor.opencode;
	if (m.canFind("gemini"))
		return Vendor.gemini;
	if (m.canFind("codex") || m.startsWith("gpt") || m.startsWith("o1")
		|| m.startsWith("o3") || m.startsWith("o4"))
		return Vendor.codex;
	return Vendor.claude;
}

/// The model id a vendor's CLI expects, recovered from the routing id (the inverse of
/// `vendorOf`): `<vendor>/<model>` yields `<model>`, a bare `<vendor>` yields empty
/// (use the CLI's default model), and any other id passes through unchanged. `vendor` is
/// the lower-case vendor name; the id's prefix matches in any case, as in `vendorOf`.
string routedModel(string model, string vendor) @safe pure
{
	alias equalsIgnoringCase = (modelChar, vendorChar) => asciiLower(modelChar) == vendorChar;
	if (model.length == vendor.length && model.startsWith!equalsIgnoringCase(vendor))
		return "";
	const prefix = vendor ~ "/";
	return model.startsWith!equalsIgnoringCase(prefix) ? model[prefix.length .. $] : model;
}

version (unittest) import fluent.asserts;

@safe unittest // routedModel strips the pi/ prefix, turns bare pi into empty and leaves claude-sonnet-4-6 unchanged
{
	routedModel("pi/anthropic/claude-sonnet-4-6", "pi").should.equal("anthropic/claude-sonnet-4-6");
	routedModel("pi", "pi").should.equal("");
	routedModel("claude-sonnet-4-6", "pi").should.equal("claude-sonnet-4-6");
}

@safe unittest // routedModel strips an upper-case PI/ or OpenCode/ prefix, turns bare PI into empty and keeps GPT-4.1 as written
{
	[
		routedModel("PI/anthropic/claude-sonnet-4-6", "pi"),
		routedModel("PI", "pi"),
		routedModel("OpenCode/openai/GPT-4.1", "opencode"),
	].should.equal(["anthropic/claude-sonnet-4-6", "", "openai/GPT-4.1"]);
}

@safe unittest // model ids map to their vendor, pi/ prefix winning over every rule, opencode over gpt and exec matching exactly
{
	const vendors = [
		"claude-sonnet-4-6": Vendor.claude,
		"": Vendor.claude,
		"something-weird": Vendor.claude,
		"executive-model": Vendor.claude,
		"gpt-5-codex": Vendor.codex,
		"gpt-4.1": Vendor.codex,
		"o1-preview": Vendor.codex,
		"o3-mini": Vendor.codex,
		"o4-mini": Vendor.codex,
		"opencode": Vendor.opencode,
		"opencode/openai/gpt-4.1": Vendor.opencode,
		"gemini-1.5-pro": Vendor.gemini,
		"exec": Vendor.exec,
		"EXEC": Vendor.exec,
		"pi": Vendor.pi,
		"PI": Vendor.pi,
		"pi/anthropic/claude-sonnet-4-6": Vendor.pi,
		"pi/openai/gpt-5": Vendor.pi,
		"pi/google/gemini-3.1-pro": Vendor.pi,
		"pi/opencode/x": Vendor.pi,
		"gpt-pilot": Vendor.codex,
		"claude-pi": Vendor.claude,
		"pipeline": Vendor.claude,
		"opencode/pi/x": Vendor.opencode,
	];
	foreach (model, vendor; vendors)
		vendorOf(model).should.equal(vendor);
}
