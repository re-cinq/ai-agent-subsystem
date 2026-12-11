module agentcore.tools.skills_tool;

import agentcore.core.env : envModel, envSkillsAuthorization, envSkillsSource;
import agentcore.kube.bundle : agentsSkillsDir, claudeConfigDir, claudeSkillsDir, claudeSettingsPath;
import agentcore.tools.initcontext : InitContext;
import agentcore.tools.skills : safeSkillName;
import agentcore.tools.tool : Tool;

/// Stage the run's skills + Claude settings into `$HOME/.claude` (HOME=/agent), where
/// headless `claude --print` auto-loads them user-scope (cwd-independent, trust-free —
/// project scope under cwd `/` is skipped), and copy them into `$HOME/.agents/skills`,
/// where Gemini CLI and Codex discover user skills. The subsystem is **consumer-agnostic**: it
/// FETCHES from the URL the recipe hands it (`resources.skillsSource`) and knows nothing
/// of the registry — nothing org-specific is baked in. Steps, all guarded + best-effort
/// (a missing/unreachable skill never fails the run):
///  1. copy the cloned repo's own `.claude/skills` (its conventions);
///  2. when a source is set: fetch the registry's `settings.json` (org session hooks);
///  3. fetch each recipe-named skill as `<source>/<name>.tar.gz` and extract it, sending
///     the run's model in an `X-Agent-Model` header a registry may use to tailor a skill,
///     and the recipe's registry credential, when it names one, as `Authorization`;
///  4. always, copy the staged skills into `$HOME/.agents/skills` (a copy: Codex skips
///     symlinks), so a repo's own skills reach Gemini and Codex too.
/// The source and model are read from the env at run time (`"$AGENT_SKILLS_SOURCE"`,
/// `"$AGENT_MODEL"`) so neither enters the shell command string; skill names are re-validated.
final class SkillsTool : Tool
{
	override string name() const @safe
	{
		return "skills";
	}

	override string[] requires() const @safe
	{
		return ["sh", "curl", "tar"];
	}

	override string[][] steps(in InitContext ctx) const @safe
	{
		string[][] result;

		// (1) the cloned repo's own skills, best-effort (clone may sit at the workspace
		// root or one level down).
		result ~= [
			"sh", "-c",
			"for d in " ~ ctx.workspaceDir ~ "/*/.claude/skills " ~ ctx.workspaceDir
				~ "/.claude/skills; do if [ -d \"$d\" ]; then mkdir -p " ~ claudeSkillsDir
				~ " && cp -r \"$d\"/. " ~ claudeSkillsDir ~ "/ 2>/dev/null || true; fi; done",
		];

		result ~= registrySteps(ctx);

		// (4) Gemini CLI and Codex read user skills from here, not from `.claude`.
		result ~= [
			"sh", "-c",
			"mkdir -p " ~ agentsSkillsDir ~ " && cp -r " ~ claudeSkillsDir ~ "/. " ~ agentsSkillsDir
				~ "/ 2>/dev/null || true",
		];

		return result;
	}
}

/// Steps (2) and (3); none when no registry is configured.
private string[][] registrySteps(in InitContext ctx) @safe
{
	if (ctx.skillsSource.length == 0)
		return [];

	// The registry URL and model, read from the env so they never enter the command string.
	const src = "\"$" ~ envSkillsSource ~ "\"";
	const modelHeader = "-H \"X-Agent-Model: $" ~ envModel ~ "\"";
	// The registry's credential goes to curl on stdin, so it never appears in an argv.
	const download = ctx.skillsAuthorized
		? "printf 'Authorization: %s\\n' \"$" ~ envSkillsAuthorization ~ "\" | curl -fsSL -H @- "
		: "curl -fsSL ";

	// (2) org settings.json (session hooks) from the registry root.
	string[][] steps = [[
		"sh", "-c",
		"mkdir -p " ~ claudeConfigDir ~ " && curl -fsSL " ~ src ~ "/settings.json -o "
			~ claudeSettingsPath ~ ".download 2>/dev/null && mv " ~ claudeSettingsPath ~ ".download "
			~ claudeSettingsPath ~ " || true",
	]];

	// (3) each named skill as a tarball, extracted into the skills dir.
	foreach (skill; ctx.skills)
		if (safeSkillName(skill))
			steps ~= [
				"sh", "-c",
				"mkdir -p " ~ claudeSkillsDir ~ " && " ~ download ~ modelHeader ~ " " ~ src ~ "/" ~ skill
					~ ".tar.gz | tar -xz -C " ~ claudeSkillsDir ~ " 2>/dev/null || true",
			];

	return steps;
}

version (unittest) import fluent.asserts;
version (unittest) import std.algorithm.searching : canFind, any;

@safe unittest
{
	auto tool = new SkillsTool;
	tool.name.should.equal("skills");
	tool.requires.should.equal(["sh", "curl", "tar"]);

	// No registry source: the repo-own copy step, then the .agents copy.
	InitContext ctx;
	ctx.workspaceDir = "/workspace";
	auto steps = tool.steps(ctx);
	steps.length.should.equal(2);
	steps[0][2].canFind("/workspace/*/.claude/skills").should.equal(true);
	steps[$ - 1][2].canFind("cp -r /agent/.claude/skills/. /agent/.agents/skills/").should.equal(true);
}

@safe unittest
{
	InitContext ctx;
	ctx.workspaceDir = "/workspace";
	ctx.skillsSource = "https://registry.example/skills";
	ctx.skills = ["review-checklist", "bad name", "../evil"];
	auto steps = (new SkillsTool).steps(ctx);

	// repo-own + settings fetch + 1 safe skill (2 unsafe names dropped) + .agents copy = 4.
	steps.length.should.equal(4);
	steps[1][2].canFind("AGENT_SKILLS_SOURCE").should.equal(true);
	steps[1][2].canFind("/settings.json").should.equal(true);
	steps[2][2].canFind("/review-checklist.tar.gz").should.equal(true);

	// Unsafe names never reach a shell step; the recipe URL is env-ref only, never a
	// literal in the command (no shell injection surface).
	steps.any!(s => s[2].canFind("evil") || s[2].canFind("bad name")).should.equal(false);
	steps.any!(s => s[2].canFind("registry.example")).should.equal(false);
}

@safe unittest
{
	InitContext ctx;
	ctx.workspaceDir = "/workspace";
	ctx.skillsSource = "https://registry.example/skills";
	ctx.skills = ["review-checklist"];
	ctx.model = "gemini-4-argon";
	auto steps = (new SkillsTool).steps(ctx);

	steps[2][2].canFind("X-Agent-Model: $AGENT_MODEL").should.equal(true);
	steps.any!(s => s[2].canFind("gemini-4-argon")).should.equal(false);
	steps[$ - 1][2].canFind("/agent/.agents/skills").should.equal(true);
	steps[$ - 1][2].canFind("/agent/.claude/skills/.").should.equal(true);
}

@safe unittest
{
	// With a registry credential, each skill download sends it as the Authorization
	// header on curl's stdin: the value is read from the env and never enters an argv.
	InitContext ctx;
	ctx.workspaceDir = "/workspace";
	ctx.skillsSource = "https://registry.example/skills";
	ctx.skills = ["review-checklist"];
	ctx.skillsAuthorized = true;
	auto steps = (new SkillsTool).steps(ctx);

	steps[2][2].canFind(
		`printf 'Authorization: %s\n' "$AGENT_SKILLS_AUTHORIZATION" | curl -fsSL -H @- -H "X-Agent-Model: $AGENT_MODEL"`)
		.should.equal(true);
	steps[2][2].canFind("/review-checklist.tar.gz | tar -xz").should.equal(true);
}

@safe unittest
{
	// Without one, the download carries no Authorization header and reads no credential.
	InitContext ctx;
	ctx.workspaceDir = "/workspace";
	ctx.skillsSource = "https://registry.example/skills";
	ctx.skills = ["review-checklist"];
	auto steps = (new SkillsTool).steps(ctx);

	steps.any!(s => s[2].canFind("AGENT_SKILLS_AUTHORIZATION")).should.equal(false);
}
