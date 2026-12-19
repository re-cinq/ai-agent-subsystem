module provision;

import std.algorithm.iteration : filter, joiner, map;
import std.algorithm.searching : canFind;
import std.array : array, join;
import std.conv : to;
import std.process : Config, environment, execute, pipe, spawnProcess, wait;
import std.string : toStringz, indexOf;

import core.sys.posix.sys.types : gid_t, uid_t;
import core.sys.posix.unistd : access, geteuid, W_OK;

import agentcore.kube.jobspec : agentUid, agentGid;

// druntime's core.sys.posix.unistd lacks lchown on some compilers (ldc's musl
// bindings); declare the POSIX prototype directly.
private extern (C) int lchown(scope const char* path, uid_t owner, gid_t group) @system nothrow @nogc;

import agentcore.crds.enums : SinkType;
import agentcore.core.env : defaultWorkspace, envCliVersion, envConversationAuth,
	envConversationAuthValue, envConversationId,
	envConversationSource, envDelivery, envFiles, envGitCredentialUrl, envMaxTurns, envMcpServers, envModel,
	envRepos, envSkills, envSkillsAuthorization, envSkillsSource, envWorkspace;
import agentcore.vendors.cliversion : cliVersionViolation;
import agentcore.vendors.select : agentForModel, agentSetupForModel;
import agentcore.output.event : EventSource, sourceFromEnv;
import agentcore.core.exec : findExecutable;
import agentcore.tools.initcontext : InitContext;
import agentcore.output.lifecycle : LifecycleEvent, Phase, Status, toJson;
import agentcore.core.log : logError;
import agentcore.output.retry : backoffMs, RetryPolicy, shouldRetry;
import agentcore.crds.output_sink : OutputSink;
import agentcore.output.output : sinksFromEnv;
import agentcore.pkgmanager.packagemanager : packagesFor;
import agentcore.pkgmanager.packagemanagerselect : packageManagerByName;
import agentcore.tools.agent_tool : AgentTool;
import agentcore.tools.files_tool : fileHeadersEnv, parseInputFiles;
import agentcore.tools.mcp_tool : parseMcpServers;
import agentcore.tools.repos : parseRepos;
import agentcore.tools.skills : parseSkills;
import agentcore.tools.tool : Retryable, Tool;
import agentcore.tools.toolselect : allTools;
import agentcore.vendors.base.setup : CliReport;

import notify : notify;

/// Build the provisioning context from the env the controller injects.
InitContext contextFromEnv()
{
	InitContext ctx;
	ctx.model = environment.get(envModel, "");
	ctx.cliVersion = environment.get(envCliVersion, "");
	ctx.repos = parseRepos(environment.get(envRepos, ""));
	ctx.workspaceDir = environment.get(envWorkspace, defaultWorkspace);
	ctx.gitCredentialUrl = environment.get(envGitCredentialUrl, "");
	ctx.courierDelivers = environment.get(envDelivery, "").length > 0;
	ctx.skills = parseSkills(environment.get(envSkills, ""));
	ctx.skillsSource = environment.get(envSkillsSource, "");
	ctx.skillsAuthorized = environment.get(envSkillsAuthorization, "").length > 0;
	ctx.conversationSource = environment.get(envConversationSource, "");
	ctx.conversationId = environment.get(envConversationId, "");
	// Where to restore INTO is the vendor's business, not the init's — Claude and
	// Codex disagree on layout, and only the adapter knows its own.
	ctx.conversationStateDir = agentForModel(ctx.model).stateDir;
	ctx.conversationAuthEnv = environment.get(envConversationAuth, "");
	// Resolve the credential's VALUE here, where the name is just a string. It is
	// named after a Kubernetes secret key, so it routinely contains dashes, and a
	// shell will not propagate a variable whose name is not a valid shell
	// identifier — no child of `sh -c` can ever read it. getenv has no such rule.
	ctx.conversationAuth = ctx.conversationAuthEnv.length
		? environment.get(ctx.conversationAuthEnv, "") : "";
	ctx.files = parseInputFiles(environment.get(envFiles, ""));
	// Each file's header block, resolved here for the same reason as the conversation
	// credential: its variable is named after a secret key a shell may not be able to read.
	foreach (file; ctx.files)
		ctx.fileHeaders ~= file.headersSecret.length ? environment.get(file.headersSecret, "") : "";
	ctx.mcpServers = parseMcpServers(environment.get(envMcpServers, ""));
	ctx.maxTurns = environment.get(envMaxTurns, "0").to!int;
	return ctx;
}

version (unittest) import fluent.asserts;

unittest
{
	// The broker the controller lifted out of the run's parameters reaches the clone,
	// so a run that has one clones through it.
	environment[envGitCredentialUrl] = "https://broker.example.com/api/github-credentials";
	scope (exit)
		environment.remove(envGitCredentialUrl);

	contextFromEnv().gitCredentialUrl.should.equal("https://broker.example.com/api/github-credentials");
}

unittest // a delivery plan in the env tells the clone that a courier pushes, and its absence that none does
{
	const without = contextFromEnv().courierDelivers;
	environment[envDelivery] = `{"branch":"agent/run-1"}`;
	scope (exit)
		environment.remove(envDelivery);

	[without, contextFromEnv().courierDelivers].should.equal([false, true]);
}

unittest
{
	// The run's input files reach the context, each with its header block resolved
	// from the dashed secret-key variable no shell could read.
	import agentcore.crds.input_file : InputFile;

	environment[envFiles] = `[{"path":"a.md","url":"https://files.example/a"},`
		~ `{"path":"b.md","url":"https://files.example/b","headers_secret":"files-auth"}]`;
	environment["files-auth"] = "Authorization: Bearer t0k";
	scope (exit)
	{
		environment.remove(envFiles);
		environment.remove("files-auth");
	}

	const ctx = contextFromEnv();

	ctx.files.should.equal([
		InputFile("a.md", "https://files.example/a"),
		InputFile("b.md", "https://files.example/b", "files-auth"),
	]);
	ctx.fileHeaders.should.equal(["", "Authorization: Bearer t0k"]);
	stepEnv(ctx).should.equal([fileHeadersEnv(1): "Authorization: Bearer t0k"]);
}

unittest
{
	// The recipe's MCP servers reach the context the init's mcp tool reads, as the
	// controller serialized them: names and URLs, the secret by name only.
	import agentcore.crds.enums : McpTransport;
	import agentcore.crds.mcp_server : McpServer;

	environment[envMcpServers] = `[{"name":"tools","transport":"http",`
		~ `"url":"https://tools-mcp/mcp","headers_secret":"tools-mcp-auth"}]`;
	scope (exit)
		environment.remove(envMcpServers);
	contextFromEnv().mcpServers.should.equal([
		McpServer("tools", McpTransport.http, "", null, "https://tools-mcp/mcp", "tools-mcp-auth"),
	]);
}

unittest // AGENT_MAX_TURNS 40 in the env reaches the context as maxTurns 40, and 0 when unset
{
	contextFromEnv().maxTurns.should.equal(0);
	environment["AGENT_MAX_TURNS"] = "40";
	scope (exit)
		environment.remove("AGENT_MAX_TURNS");

	contextFromEnv().maxTurns.should.equal(40);
}

unittest // AGENT_CLI_VERSION 0.142.5 in the env reaches the context as cliVersion
{
	import agentcore.core.env : envCliVersion;

	environment[envCliVersion] = "0.142.5";
	scope (exit)
		environment.remove(envCliVersion);

	contextFromEnv().cliVersion.should.equal("0.142.5");
}

unittest // a run whose cliVersion is 1.0.0; rm -rf / returns 2 and emits one failed init event with reason cli-version
{
	import std.file : exists, readText, remove, tempDir;
	import std.path : buildPath;
	import std.string : splitLines;
	import vibe.data.json : parseJsonString;

	const eventsFile = buildPath(tempDir, "provision-cli-version-events.log");
	if (eventsFile.exists)
		remove(eventsFile);
	environment["AGENT_SINKS"] = `[{"type":"file","path":"` ~ eventsFile ~ `"}]`;
	scope (exit)
	{
		environment.remove("AGENT_SINKS");
		if (eventsFile.exists)
			remove(eventsFile);
	}
	InitContext ctx;
	ctx.model = "gpt-5-codex";
	ctx.cliVersion = "1.0.0; rm -rf /";

	const code = provision(ctx);

	string[] failedReasons;
	foreach (line; readText(eventsFile).splitLines)
	{
		const event = parseJsonString(line)["event"];
		if (event["status"].get!string == "failed")
			failedReasons ~= event["reason"].get!string;
	}
	[code].should.equal([2]);
	failedReasons.should.equal(["cli-version"]);
}

/// Provision the agent's environment: install any missing prerequisites, then run
/// each active tool's steps, reporting lifecycle to the configured sinks. Returns
/// the first non-zero step exit code, 2 for a setup failure, or 0 on success.
int provision(InitContext ctx)
{
	const sinks = sinksFromEnv();
	const source = sourceFromEnv();
	auto active = activeTools(ctx);

	notify(sinks, source, LifecycleEvent(Phase.init_, Status.started).toJson);

	const versionViolation = cliVersionViolation(agentSetupForModel(ctx.model).name, ctx.cliVersion);
	if (versionViolation.length)
		return fail(sinks, source, "[init] " ~ versionViolation, failedReason("cli-version"), 2);

	// Every agent-CLI installer writes into $HOME (~/.local/bin, ~/.opencode/bin,
	// …); it must be set and writable when one is active.
	if (active.canFind!(t => cast(AgentTool) t !is null) && !homeWritable())
		return fail(sinks, source,
			"[init] HOME is unset or not writable; the agent CLI installer needs it",
			failedReason("home"), 2);

	if (const code = ensurePrerequisites(active, sinks, source))
		return code;

	foreach (tool; active)
	{
		notify(sinks, source, LifecycleEvent(Phase.init_, Status.running, tool.name).toJson);
		// Where the CLI comes from is only knowable before the steps put it on PATH.
		const report = cliReportOf(tool);
		const origin = report is null ? "" : cast(string) report.origin;
		const outcome = runToolSteps(tool, ctx, (int ms) { napMs(ms); });
		if (outcome.code != 0)
			return fail(sinks, source,
				"[init] " ~ tool.name ~ " step failed (exit " ~ outcome.code.to!string ~ "): "
					~ redactUrlCredentials(outcome.step),
				failedStep(tool.name, outcome), outcome.code);
		if (report !is null)
			notify(sinks, source,
				installedEvent(tool.name, cliVersion(report.versionCommand), origin).toJson);
	}

	// This init runs as root; the agent container runs as agentUid/agentGid (jobspec
	// nonRootSecurity). fsGroup only chowns the volume roots at mount — everything the
	// provisioning above created is root-owned 0755, so the agent could neither write
	// its HOME (Claude fails on mkdir $HOME/.claude/session-env) nor edit the cloned
	// workspace. Hand both trees over before declaring init done.
	if (geteuid() == 0)
		foreach (root; [environment.get("HOME", ""), ctx.workspaceDir])
			if (!chownTree(root))
				return fail(sinks, source,
					"[init] chown of " ~ root ~ " to the agent uid failed",
					failedReason("chown"), 2);

	notify(sinks, source, LifecycleEvent(Phase.init_, Status.succeeded).toJson);
	return 0;
}

version (unittest)
{
	import agentcore.output.retry : RetryPolicy;

	/// Fails its one step until its flag file exists, and leaves the flag behind —
	/// the shape of a clone GitHub refuses once and honors moments later.
	private final class FlakyTool : Tool, Retryable
	{
		private string flag;

		this(string flag) @safe
		{
			this.flag = flag;
		}

		override string name() const @safe
		{
			return "flaky";
		}

		override string[] requires() const @safe
		{
			return [];
		}

		override string[][] steps(in InitContext) const @safe
		{
			return [["sh", "-c", "test -f " ~ flag ~ " || { : > " ~ flag ~ "; exit 128; }"]];
		}

		override RetryPolicy retryPolicy() const @safe
		{
			return RetryPolicy(3, 5000, 10000);
		}
	}

	private final class BrokenTool : Tool
	{
		private string script;

		this(string script = "exit 7") @safe
		{
			this.script = script;
		}

		override string name() const @safe
		{
			return "broken";
		}

		override string[] requires() const @safe
		{
			return [];
		}

		override string[][] steps(in InitContext) const @safe
		{
			return [["sh", "-c", script]];
		}
	}
}

unittest
{
	// A Retryable tool whose step fails once is run whole again after one backoff
	// and passes — the flag its first try left behind is what the retry finds.
	import std.conv : to;
	import std.file : exists, remove, tempDir;
	import std.process : thisProcessID;

	const flag = tempDir ~ "/agentcore-flaky-" ~ thisProcessID.to!string;
	scope (exit)
		if (flag.exists)
			remove(flag);
	int[] naps;

	const outcome = runToolSteps(new FlakyTool(flag), InitContext.init, (int ms) { naps ~= ms; });

	outcome.code.should.equal(0);
	naps.should.equal([5000]);
}

unittest // a step that prints "fatal: repository not found" on stderr and exits 128 fails with that line as its error
{
	const outcome = runToolSteps(new BrokenTool(
		"echo 'Cloning into /ws/app...' >&2; echo 'fatal: repository not found' >&2; exit 128"),
		InitContext.init, (int) {});

	outcome.should.equal(ToolOutcome(128,
		"sh -c echo 'Cloning into /ws/app...' >&2; echo 'fatal: repository not found' >&2; exit 128",
		"Cloning into /ws/app... | fatal: repository not found"));
}

unittest // the failed git event reports exit code 128 with git's error as its reason
{
	const ev = failedStep("git", ToolOutcome(128, "git clone", "fatal: repository not found"));

	[ev.exitCode.to!string, ev.reason].should.equal(["128", "fatal: repository not found"]);
}

unittest
{
	// A tool that is not Retryable keeps failing fast: its first exit code is final
	// and nothing sleeps.
	int[] naps;

	const outcome = runToolSteps(new BrokenTool, InitContext.init, (int ms) { naps ~= ms; });

	outcome.should.equal(ToolOutcome(7, "sh -c exit 7"));
	naps.length.should.equal(0);
}

/// Recursively hand `root` (and everything under it) to the agent uid/gid. Symlinks
/// are re-owned, never followed — a repo can contain hostile links. Missing/empty
/// roots are fine (nothing to hand over).
private bool chownTree(string root)
{
	import std.file : dirEntries, exists, SpanMode;

	if (root.length == 0 || !root.exists)
		return true;

	bool ok = lchown(root.toStringz, agentUid, agentGid) == 0;
	foreach (entry; dirEntries(root, SpanMode.depth, false))
		ok = lchown(entry.name.toStringz, agentUid, agentGid) == 0 && ok;
	return ok;
}

/// What running one tool's steps came to: 0 with an empty step on success, or the
/// first failing step (joined for the log) with its exit code and the last lines it
/// wrote to stderr, redacted.
private struct ToolOutcome
{
	int code;
	string step;
	string error;
}

/// Run `tool`'s steps in order, stopping at the first failure. A `Retryable` tool's
/// whole list is then run again, up to its policy's attempts with its backoff slept
/// through `nap` — its sequences re-establish their own preconditions, so the retry
/// is the same provisioning a moment later. Every other tool keeps failing fast.
private ToolOutcome runToolSteps(const Tool tool, in InitContext ctx,
	scope void delegate(int ms) nap)
{
	const policy = retryPolicyOf(tool);
	for (int attempt = 1;; attempt++)
	{
		const outcome = runStepsOnce(tool, ctx);
		if (outcome.code == 0 || !shouldRetry(attempt, policy))
			return outcome;
		logError("[init] " ~ tool.name ~ " step failed (exit " ~ outcome.code.to!string
			~ "); running the tool again");
		nap(backoffMs(attempt, policy));
	}
}

private ToolOutcome runStepsOnce(const Tool tool, in InitContext ctx)
{
	foreach (step; tool.steps(ctx))
	{
		const result = runStep(step, stepEnv(ctx));
		if (result.code != 0)
			return ToolOutcome(result.code, step.join(" "), result.error);
	}
	return ToolOutcome(0, "", "");
}

/// One run and no sleeping for a tool that never declared itself Retryable.
private RetryPolicy retryPolicyOf(const Tool tool)
{
	auto retryable = cast(const Retryable) tool;
	return retryable is null ? RetryPolicy(1, 0, 0) : retryable.retryPolicy();
}

/// Blocking sleep between a Retryable tool's runs; the init has nothing else to do.
private void napMs(int ms)
{
	import core.thread : Thread;
	import core.time : msecs;

	Thread.sleep(ms.msecs);
}

/// The tools this run needs, in execution order — those whose `steps` are non-empty.
private Tool[] activeTools(in InitContext ctx)
{
	Tool[] active;
	foreach (tool; allTools(ctx))
		if (tool.steps(ctx).length)
			active ~= tool;
	return active;
}

/// Install any prerequisites the active tools (and http notifications) need but
/// that aren't already on `PATH`, using the package manager detected from the
/// distro. A no-op when nothing is missing.
private int ensurePrerequisites(Tool[] active, const OutputSink[] sinks, in EventSource source)
{
	auto missing = neededExecutables(active, sinks).filter!(e => findExecutable(e).length == 0).array;
	if (missing.length == 0)
		return 0;

	const pmName = detectPackageManager();
	if (pmName.length == 0)
		return fail(sinks, source,
			"[init] missing prerequisites and no supported package manager: " ~ missing.join(", "),
			failedReason("no-package-manager"), 2);

	notify(sinks, source, LifecycleEvent(Phase.init_, Status.installing, pmName).toJson);
	auto pkgs = missing.map!packagesFor.joiner.array;
	foreach (step; packageManagerByName(pmName).installSteps(pkgs))
	{
		const code = runStep(step).code;
		if (code != 0)
			return fail(sinks, source,
				"[init] prerequisite install failed (exit " ~ code.to!string ~ "): "
					~ redactUrlCredentials(step.join(" ")),
				failedReason("install"), code);
	}

	auto still = missing.filter!(e => findExecutable(e).length == 0).array;
	if (still.length)
		return fail(sinks, source,
			"[init] prerequisites still missing after install: " ~ still.join(", "),
			failedReason("prerequisites"), 2);
	return 0;
}

/// The executables the run needs: each active tool's `requires`, plus `curl` when
/// an http sink is configured (notifications POST through the curl CLI).
private string[] neededExecutables(Tool[] active, const OutputSink[] sinks)
{
	string[] needed;
	foreach (tool; active)
		foreach (exe; tool.requires)
			if (!needed.canFind(exe))
				needed ~= exe;
	if (sinks.canFind!(s => s.type == SinkType.http) && !needed.canFind("curl"))
		needed ~= "curl";
	return needed;
}

/// Probe `PATH` for a supported package manager; "" when none is found.
string detectPackageManager()
{
	if (findExecutable("apt-get").length)
		return "apt";
	if (findExecutable("dnf").length)
		return "dnf";
	if (findExecutable("apk").length)
		return "apk";
	return "";
}

/// Values a step needs that only THIS process can read: the conversation credential
/// and the input files' header blocks, whose variables are named after Kubernetes
/// secret keys and are therefore invisible to any shell. Empty when none is configured.
private string[string] stepEnv(in InitContext ctx)
{
	string[string] env;

	if (ctx.conversationAuth.length)
		env[envConversationAuthValue] = ctx.conversationAuth;
	foreach (i, headers; ctx.fileHeaders)
		if (headers.length)
			env[fileHeadersEnv(i)] = headers;

	return env;
}

/// A step's exit code and, when it failed, why: the last lines it wrote to stderr.
private struct StepResult
{
	int code;
	string error;
}

/// Run one argv step with inherited stdout. Its stderr still reaches the pod log line
/// by line, and its last lines are kept, so a failure can say what the step said (a
/// `git clone` exiting 128 reported nothing else). 2 when the executable isn't on
/// `PATH` (a clean failure instead of a deep exception).
private StepResult runStep(string[] step, string[string] extraEnv = null)
{
	import std.stdio : stderr, stdin, stdout;

	if (findExecutable(step[0]).length == 0)
	{
		logError("[init] not found on PATH: " ~ step[0]);
		return StepResult(2, "not found on PATH: " ~ step[0]);
	}
	try
	{
		// The step's own environment, plus the values only this process could read.
		auto env = environment.toAA;
		foreach (k, v; extraEnv)
			env[k] = v;

		auto errors = pipe();
		auto pid = spawnProcess(step, stdin, stdout, errors.writeEnd, env);
		string[] said;
		foreach (line; errors.readEnd.byLineCopy)
		{
			stderr.writeln(line);
			said ~= line;
		}
		const code = wait(pid);
		return StepResult(code, code == 0 ? "" : lastWords(said));
	}
	catch (Exception e)
	{
		logError("[init] failed to run " ~ step[0] ~ ": " ~ e.msg);
		return StepResult(1, "failed to run " ~ step[0] ~ ": " ~ e.msg);
	}
}

/// The last five non-empty lines a step wrote to stderr, joined with ` | `, at most
/// 500 characters (the end kept), credentials in a url redacted. A progress line
/// redrawn with `\r` counts as its last state.
string lastWords(const string[] lines) @safe pure
{
	import std.algorithm.iteration : map;
	import std.string : lastIndexOf, strip;

	enum keep = 5;
	enum limit = 500;
	string[] spoken;
	foreach (line; lines)
	{
		const cut = line.lastIndexOf('\r');
		const text = (cut < 0 ? line : line[cut + 1 .. $]).strip;
		if (text.length)
			spoken ~= text;
	}
	const said = redactUrlCredentials(spoken[spoken.length > keep ? $ - keep : 0 .. $].join(" | "));
	return said.length > limit ? said[$ - limit .. $] : said;
}

@safe unittest // the last five of seven stderr lines, a \r-redrawn progress line read as its end, blanks skipped
{
	lastWords(["one", "two", "three", "four", "", "Receiving objects:  10%\rReceiving objects: 100%",
		"fatal: early EOF", "fatal: fetch-pack: invalid index-pack output"])
		.should.equal("three | four | Receiving objects: 100% | fatal: early EOF | fatal: fetch-pack: invalid index-pack output");
}

@safe unittest // a 600-character stderr line keeps its last 500 characters
{
	import std.array : replicate;

	lastWords(["a".replicate(100) ~ "b".replicate(500)]).should.equal("b".replicate(500));
}

@safe unittest // a token in a url git printed on stderr is redacted
{
	lastWords(["fatal: unable to access 'https://x-access-token:ghs_1@github.com/o/r/'"])
		.should.equal("fatal: unable to access 'https://<redacted>@github.com/o/r/'");
}

/// Report a failure: log it, emit `ev` (a `failed` lifecycle event), return `code`.
private int fail(const OutputSink[] sinks, in EventSource src, string logMsg, LifecycleEvent ev, int code)
{
	logError(logMsg);
	notify(sinks, src, ev.toJson);
	return code;
}

/// The agent CLI report behind `tool`, or null for a tool that installs no CLI or
/// whose setup reports nothing.
private const(CliReport) cliReportOf(Tool tool)
{
	auto agentTool = cast(AgentTool) tool;
	return agentTool is null ? null : agentTool.report;
}

/// Ask the installed CLI for its version. "" when it cannot say — the event then
/// goes out without one; reporting never fails the init. Only stdout is parsed, so
/// a warning the CLI prints on stderr cannot pass for its version.
private string cliVersion(string[] versionCommand)
{
	try
	{
		const result = execute(versionCommand, null, Config.stderrPassThrough);
		return result.status == 0 ? versionIn(result.output) : "";
	}
	catch (Exception)
		return "";
}

/// The version in a CLI's `--version` output: its first word that starts with a
/// digit (`2.1.311 (Claude Code)`, `codex-cli 0.46.0`). "" when there is none.
string versionIn(string output) @safe pure
{
	import std.ascii : isDigit;
	import std.string : split;

	foreach (word; output.split)
		if (word[0].isDigit)
			return word;
	return "";
}

@safe unittest
{
	versionIn("2.1.311 (Claude Code)\n").should.equal("2.1.311");
	versionIn("codex-cli 0.46.0").should.equal("0.46.0");
	versionIn("no version here").should.equal("");
	versionIn("").should.equal("");
}

/// An `installed` init event: the agent CLI `tool` is in HOME at `version`, from `origin`.
private LifecycleEvent installedEvent(string tool, string version_, string origin)
{
	LifecycleEvent ev = {phase: Phase.init_, status: Status.installed, tool: tool};
	ev.version_ = version_;
	ev.origin = origin;
	return ev;
}

/// A `failed` init event explained by a short reason slug ("home", "install", …).
private LifecycleEvent failedReason(string reason)
{
	LifecycleEvent ev = {phase: Phase.init_, status: Status.failed};
	ev.reason = reason;
	return ev;
}

/// A `failed` init event for a tool step that exited non-zero, its stderr as the reason.
private LifecycleEvent failedStep(string tool, in ToolOutcome outcome)
{
	LifecycleEvent ev = {phase: Phase.init_, status: Status.failed, tool: tool};
	ev.exitCode = outcome.code;
	ev.reason = outcome.error;
	return ev;
}

/// True when $HOME is set and writable — the installer's home for `~/.local/bin`.
private bool homeWritable()
{
	const home = environment.get("HOME", "");
	return home.length > 0 && access(home.toStringz, W_OK) == 0;
}

/// Redact any `scheme://userinfo@host` credentials from a step string before it is
/// logged or emitted to a sink, so a repo url that carried embedded credentials never
/// reaches pod logs. Defense in depth behind repoUrl, which already strips userinfo.
string redactUrlCredentials(string s) @safe pure
{
	string result;
	size_t i = 0;
	while (i < s.length)
	{
		const rel = s[i .. $].indexOf("://");
		if (rel < 0)
		{
			result ~= s[i .. $];
			break;
		}
		const schemeEnd = i + rel + 3;
		result ~= s[i .. schemeEnd];
		size_t j = schemeEnd;
		ptrdiff_t at = -1;
		while (j < s.length && s[j] != ' ' && s[j] != '/' && s[j] != '?' && s[j] != '#')
		{
			if (s[j] == '@')
				at = j;
			j++;
		}
		result ~= at >= 0 ? "<redacted>@" ~ s[at + 1 .. j] : s[schemeEnd .. j];
		i = j;
	}
	return result;
}

version (unittest) import fluent.asserts;

@safe unittest
{
	// #117: credentials embedded in a url are redacted from a logged/emitted step string.
	redactUrlCredentials("git clone -- https://user:tok@github.com/o/app /ws/app")
		.should.equal("git clone -- https://<redacted>@github.com/o/app /ws/app");
	// a url without userinfo is untouched.
	redactUrlCredentials("git clone -- https://github.com/o/app /ws/app")
		.should.equal("git clone -- https://github.com/o/app /ws/app");
	// an '@' in a query (no path) is not credentials — the host is not swallowed.
	redactUrlCredentials("curl https://host?next=a@b")
		.should.equal("curl https://host?next=a@b");
}
