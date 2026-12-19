module agentcore.vendors.gemini.setup;

import agentcore.crds.mcp_server : McpServer;
import agentcore.kube.bundle : geminiBypassPolicyPath, geminiExperimentsPath, geminiMcpSettingsPath,
	initializerPath;
import agentcore.vendors.base.setup : AgentSetup, McpSettings, TurnLimitSettings;
import agentcore.vendors.gemini.experiments : geminiExperimentsJson;
import agentcore.vendors.gemini.mcp : geminiMcpServersJson;
import agentcore.vendors.gemini.policy : geminiBypassPolicyToml;

/// The gemini-cli release a run installs unless the operator picks another. Pinned,
/// because a release can change what a headless run is allowed to do: 0.63.0 refuses,
/// in non-interactive mode, any shell command whose flags appeared in an earlier
/// command's output (its taint check runs after the policy, so the bypass policy
/// cannot allow it), which left runs unable to use `grep -n` or `git -C` a few minutes in. Raise it deliberately.
/// Re-read at 0.68.0 on 2026-11-11 (scheduler.ts, `hasTaintedOrBuildFileRisk()` in
/// the bundle): after the policy engine allows a shell call, the scheduler turns
/// ALLOW into DENY whenever the session is not interactive and the command carries a
/// flag taken from earlier tool output or is a build/test command run after a build
/// file was modified. Only a person's confirmation clears it, and no setting, policy
/// or hook can, so the pin stays.
enum geminiCliVersion = "0.62.0";

/// gemini-cli sets empty `GIT_CONFIG_VALUE_n` pairs, among them `diff.external=""`,
/// which makes `git diff` die. This `git` wrapper drops every pair with an empty value,
/// renumbers the rest and runs the next real git on the PATH. The pod puts
/// `~/.local/bin` first, so the shells gemini-cli starts find it before git.
enum gitConfigWrapper = `#!/usr/bin/env bash
kept=0
for ((index = 0; index < ${GIT_CONFIG_COUNT:-0}; index++)); do
  key="GIT_CONFIG_KEY_$index" value="GIT_CONFIG_VALUE_$index"
  setting="${!key-}" content="${!value-}"
  unset "$key" "$value"
  [ -n "$content" ] || continue
  export "GIT_CONFIG_KEY_$kept=$setting" "GIT_CONFIG_VALUE_$kept=$content"
  kept=$((kept + 1))
done
[ -z "${GIT_CONFIG_COUNT-}" ] || export GIT_CONFIG_COUNT=$kept
for git in $(type -aP git); do
  [ "$git" -ef "$0" ] || exec "$git" "$@"
done
echo "git: command not found" >&2
exit 127`;

/// Install the Gemini CLI from its npm tarball, without npm. Gemini ships no
/// curl installer — the URL v0.10.8 used (dl.google.com/gemini/install.sh)
/// does not exist and 404s every gemini run at init — and the init container
/// is debian-slim with no node, so `npm install -g` cannot run where install
/// steps run. What slim DOES have is curl and tar, and the @google/gemini-cli
/// package is a dependency-free self-contained bundle (`bin` -> bundle/
/// gemini.js, zero deps), so the tarball itself is the whole install: fetch it to a
/// file, check it against the sha512 `dist.integrity` the registry lists for that
/// version, extract into the shared HOME, and drop a `node` wrapper on the path. Any
/// failure removes the tarball and installs nothing. The
/// wrapper resolves $HOME at run time, in the main container, which is also
/// the container that actually has node — gemini-cli needs node >= 20 there
/// regardless of how it is installed. Guarded by `command -v` so a pre-baked
/// CLI or an init-container retry is a no-op; any later command that fails fails
/// the step (`-e`, outside an `||` list, which would switch it off).
final class GeminiSetup : AgentSetup, McpSettings, TurnLimitSettings
{
	private string cliVersion;

	/// `cliVersion` is the gemini-cli release to install.
	this(string cliVersion = geminiCliVersion) @safe
	{
		this.cliVersion = cliVersion;
	}

	/// gemini-cli has no flag for MCP servers; it reads them from `mcpServers` in its
	/// settings. The init re-enters its own binary to merge this run's servers into the
	/// CLI's user settings file (`initializerPath mcp-settings <file> mcpServers <servers>`): the
	/// system scope v0.11.2 used is refused for a directory uid 1000 owns, and the
	/// slim init image has nothing that can merge JSON in a shell. Emitted for every
	/// Gemini run, servers or none: a continued conversation restores `.gemini` whole,
	/// so an empty `mcpServers` is how a server from a previous run stops being read
	/// with a secret nothing injects any more. The servers ride an argument, never a
	/// script text.
	///
	/// The second step writes the experiments file `GEMINI_EXP` names (see
	/// `GeminiAgent.env`). It rides this tool because it must land last, after a
	/// restored conversation: the restore extracts a previous run's `.gemini` over
	/// the directory, and a stale file from it would otherwise win. Path and JSON
	/// are positional arguments, never script text.
	///
	/// The third writes the bypass policy the same way and for the same reason. It is
	/// inert unless a bypass run's command names it with `--policy` (`GeminiAgent`).
	override string[][] mcpSteps(in McpServer[] servers) const @safe
	{
		enum write = `mkdir -p "$(dirname "$1")" && printf '%s\n' "$2" > "$1"`;

		return [
			[initializerPath, "mcp-settings", geminiMcpSettingsPath, "mcpServers", geminiMcpServersJson(servers)],
			["bash", "-c", write, "write-experiments", geminiExperimentsPath, geminiExperimentsJson],
			["bash", "-c", write, "write-policy", geminiBypassPolicyPath, geminiBypassPolicyToml],
		];
	}

	/// gemini-cli has no flag for a turn cap; it reads `model.maxSessionTurns`. -1 clears
	/// the cap a restored conversation brought back. In the 0.62.0 source a headless run
	/// counts its own turns, not the restored ones, and exits with an error past the cap.
	override string[][] turnLimitSteps(int maxTurns) const @safe
	{
		import std.conv : to;

		return [[initializerPath, "mcp-settings", geminiMcpSettingsPath, "model.maxSessionTurns",
			(maxTurns > 0 ? maxTurns : -1).to!string]];
	}

	override string name() const @safe
	{
		return "gemini";
	}

	override string[] requires() const @safe
	{
		return ["bash", "curl", "tar", "sha512sum", "base64"];
	}

	override string[][] installSteps() const @safe
	{
		enum writeWrapper = `mkdir -p "$HOME/.local/bin" && printf '%s\n' "$1" > "$HOME/.local/bin/git" && chmod +x "$HOME/.local/bin/git"`;

		return [[
			"bash", "-euo", "pipefail", "-c",
			`command -v gemini >/dev/null 2>&1 && exit 0
share="$HOME/.local/share/gemini-cli"
tarball="$share/gemini-cli.tgz"
fail() { rm -f "$tarball"; echo "Gemini CLI ` ~ cliVersion ~ `: $1" >&2; exit 1; }
mkdir -p "$share" "$HOME/.local/bin"
metadata=$(curl -fsSL "https://registry.npmjs.org/@google/gemini-cli/` ~ cliVersion ~ `") || fail "cannot fetch its npm metadata"
integrity=$(printf '%s' "$metadata" | tr -d ' \t\r\n' | grep -o '"integrity":"sha512-[A-Za-z0-9+/]*=*"' | cut -d'"' -f4 || true)
expected=$(printf '%s' "${integrity#sha512-}" | base64 -d | od -An -v -tx1 | tr -d ' \n') || fail "npm integrity is not valid base64"
[ "${#expected}" -eq 128 ] || fail "npm metadata lists no sha512 integrity"
curl -fsSL -o "$tarball" "https://registry.npmjs.org/@google/gemini-cli/-/gemini-cli-` ~ cliVersion ~ `.tgz" || fail "download failed"
echo "$expected  $tarball" | sha512sum -c - >/dev/null || fail "download does not match its npm integrity"
tar -xzf "$tarball" -C "$share"
rm -f "$tarball"
printf '#!/usr/bin/env bash\nexec node "$HOME/.local/share/gemini-cli/package/bundle/gemini.js" "$@"\n' > "$HOME/.local/bin/gemini"
chmod +x "$HOME/.local/bin/gemini"`,
		], ["bash", "-c", writeWrapper, "write-git-wrapper", gitConfigWrapper]];
	}
}

version (unittest) import fluent.asserts;
version (unittest) import std.algorithm.searching : canFind;

@safe unittest
{
	auto gemini = new GeminiSetup;
	gemini.name.should.equal("gemini");
	gemini.requires.canFind("sha512sum").should.equal(true);
	gemini.requires.canFind("base64").should.equal(true);

	auto steps = gemini.installSteps;
	steps.length.should.equal(2);
	steps[0][0 .. 4].should.equal(["bash", "-euo", "pipefail", "-c"]);
	// The npm registry tarball, not an installer script: no gemini curl
	// installer exists (v0.10.8's URL 404ed every run), and the package is a
	// dependency-free bundle, so the tarball IS the install.
	steps[0][4].canFind("registry.npmjs.org/@google/gemini-cli").should.equal(true);
	steps[0][4].canFind("tar -xz").should.equal(true);
	steps[0][4].canFind("bundle/gemini.js").should.equal(true);
	steps[0][4].canFind("command -v gemini").should.equal(true);
}

@safe unittest
{
	// The CLI is pinned, never `latest`: a release changes what a headless run may do,
	// and 0.63.0 started refusing shell calls the bypass policy allows. Re-read at
	// 0.68.0 on 2026-11-11: the scheduler still turns an allowed shell call into a
	// denial when the session is not interactive and the command has a flag taken from
	// earlier output, or is a build/test command after a build file was modified; no
	// setting, policy or hook overrides it, so do not raise the pin without re-checking.
	const script = (new GeminiSetup).installSteps[0][4];
	script.canFind("/latest").should.equal(false);
	script.canFind("gemini-cli-0.62.0.tgz").should.equal(true);
}

version (unittest)
{
	import std.conv : octal, to;
	import std.algorithm.iteration : filter;
	import std.file : exists, mkdirRecurse, read, rmdirRecurse, setAttributes, symlink, tempDir, write;
	import std.path : buildPath;
	import std.process : Config, execute;

	import agentcore.core.exec : findExecutable;

	enum otherGeminiVersion = "0.61.0";

	/// A throwaway pod in a temp dir: an empty HOME and a `bin` that is the whole PATH
	/// (the tools the step may use, plus a stand-in `curl` that logs its calls, serves
	/// each URL from `serve/` and exits 22, as `curl -f` does on a 404, for any other).
	string geminiSandbox(string name)
	{
		const root = buildPath(tempDir, "agentcore-gemini-setup-" ~ name);
		if (root.exists)
			rmdirRecurse(root);
		const bin = buildPath(root, "bin");
		mkdirRecurse(buildPath(root, "home"));
		mkdirRecurse(bin);
		foreach (tool; ["bash", "sh", "mkdir", "tar", "gzip", "chmod", "cat", "cp", "grep", "tr", "cut", "head",
				"sha256sum", "sha512sum", "base64", "od", "sed", "rm", "mv"])
			symlink(findExecutable(tool), buildPath(bin, tool));
		write(buildPath(bin, "curl"), "#!/bin/sh\necho \"$@\" >> '" ~ geminiCurlLog(root) ~ `'
out=
url=
while [ $# -gt 0 ]; do
	case "$1" in
		-o) out="$2"; shift ;;
		http*) url="$1" ;;
	esac
	shift
done
file='` ~ buildPath(root, "serve") ~ `'/"$(echo "$url" | tr '/:' '__')"
[ -f "$file" ] || exit 22
if [ -n "$out" ]; then cp "$file" "$out"; else cat "$file"; fi
`);
		setAttributes(buildPath(bin, "curl"), octal!755);
		return root;
	}

	/// A sandbox whose image already ships a `gemini`.
	string sandboxWithGemini(string name)
	{
		const root = geminiSandbox(name);
		const gemini = buildPath(root, "bin", "gemini");
		write(gemini, "#!/bin/sh\necho 1.0.0\n");
		setAttributes(gemini, octal!755);
		return root;
	}

	string geminiCurlLog(string root)
	{
		return buildPath(root, "curl.log");
	}

	auto runInGeminiSandbox(string root, string[] step)
	{
		const home = buildPath(root, "home");
		const path = buildPath(home, ".local", "bin") ~ ":" ~ buildPath(root, "bin");
		return execute(step, ["HOME": home, "PATH": path], Config.newEnv);
	}

	void serveFile(string root, string url, string path)
	{
		import std.array : replace;
		import std.file : copy;

		mkdirRecurse(buildPath(root, "serve"));
		copy(path, buildPath(root, "serve", url.replace("/", "_").replace(":", "_")));
	}

	string tarballUrl(string cliVersion)
	{
		return "https://registry.npmjs.org/@google/gemini-cli/-/gemini-cli-" ~ cliVersion ~ ".tgz";
	}

	string metadataUrl(string cliVersion)
	{
		return "https://registry.npmjs.org/@google/gemini-cli/" ~ cliVersion;
	}

	/// A package tarball with an empty bundle/gemini.js, served at `cliVersion`'s URL.
	string serveTarball(string root, string cliVersion)
	{
		const tarball = buildPath(root, "gemini-cli.tgz");
		mkdirRecurse(buildPath(root, "npm", "package", "bundle"));
		write(buildPath(root, "npm", "package", "bundle", "gemini.js"), "");
		execute(["tar", "-czf", tarball, "-C", buildPath(root, "npm"), "package"]).status.should.equal(0);
		serveFile(root, tarballUrl(cliVersion), tarball);
		return tarball;
	}

	string integrityOf(const(void)[] bytes)
	{
		import std.base64 : Base64;
		import std.digest.sha : sha512Of;

		return "sha512-" ~ Base64.encode(sha512Of(cast(const(ubyte)[]) bytes)).idup;
	}

	/// What the registry answers for a version, on one line: a wrong `shasum` beside the
	/// `integrity` wanted, which is left out when empty.
	string metadataJson(string cliVersion, string integrity)
	{
		import std.array : replicate;

		return `{"name":"@google/gemini-cli","version":"` ~ cliVersion ~ `","dist":{"shasum":"` ~ "b".replicate(40)
			~ `","tarball":"` ~ tarballUrl(cliVersion) ~ `","fileCount":449,`
			~ (integrity.length ? `"integrity":"` ~ integrity ~ `",` : "") ~ `"signatures":[]}}`;
	}
}

unittest // gemini 0.62.0 and 0.61.0 install the wrapper when the npm integrity matches the tarball
{
	foreach (cliVersion; [geminiCliVersion, otherGeminiVersion])
	{
		const root = geminiSandbox("download-" ~ cliVersion);
		scope (exit)
			rmdirRecurse(root);
		const tarball = serveTarball(root, cliVersion);
		write(buildPath(root, "metadata.json"), metadataJson(cliVersion, integrityOf(read(tarball))));
		serveFile(root, metadataUrl(cliVersion), buildPath(root, "metadata.json"));

		foreach (step; (new GeminiSetup(cliVersion)).installSteps)
			runInGeminiSandbox(root, step).status.should.equal(0);

		[cliVersion,
			buildPath(root, "home", ".local", "share", "gemini-cli", "package", "bundle", "gemini.js").exists ? "unpacked" : "not unpacked",
			buildPath(root, "home", ".local", "bin", "gemini").exists ? "installed" : "not installed"]
			.should.equal([cliVersion, "unpacked", "installed"]);
	}
}

unittest // gemini installs and unpacks nothing when the npm integrity differs from the tarball, is absent or the metadata is missing
{
	import std.array : replace;

	foreach (cliVersion; [geminiCliVersion, otherGeminiVersion])
	{
		const documents = [
			"differing integrity": metadataJson(cliVersion, integrityOf("some other package")),
			"no integrity": metadataJson(cliVersion, ""),
			"missing metadata": "",
		];

		foreach (reason, document; documents)
		{
			const root = geminiSandbox("refused-" ~ cliVersion ~ reason.replace(" ", "-"));
			scope (exit)
				rmdirRecurse(root);
			serveTarball(root, cliVersion);
			foreach (served; [document].filter!(text => text.length))
			{
				write(buildPath(root, "metadata.json"), served);
				serveFile(root, metadataUrl(cliVersion), buildPath(root, "metadata.json"));
			}

			const result = runInGeminiSandbox(root, (new GeminiSetup(cliVersion)).installSteps[0]);

			[reason, result.status != 0 ? "fails" : "succeeds",
				buildPath(root, "home", ".local", "bin", "gemini").exists ? "installed" : "not installed",
				buildPath(root, "home", ".local", "share", "gemini-cli", "package").exists ? "unpacked" : "not unpacked"]
				.should.equal([reason, "fails", "not installed", "not unpacked"]);
		}
	}
}

unittest // gemini already on PATH makes a non-default version's step a no-op without a download
{
	const root = sandboxWithGemini("present");
	scope (exit)
		rmdirRecurse(root);

	foreach (step; (new GeminiSetup(otherGeminiVersion)).installSteps)
		runInGeminiSandbox(root, step).status.should.equal(0);

	geminiCurlLog(root).exists.should.equal(false);
}

unittest // a gemini tarball the registry does not serve fails the step without writing the wrapper
{
	const root = geminiSandbox("failed-download");
	scope (exit)
		rmdirRecurse(root);

	write(buildPath(root, "metadata.json"), metadataJson(geminiCliVersion, integrityOf("the package")));
	serveFile(root, metadataUrl(geminiCliVersion), buildPath(root, "metadata.json"));

	runInGeminiSandbox(root, (new GeminiSetup).installSteps[0]).status.should.not.equal(0);

	buildPath(root, "home", ".local", "bin", "gemini").exists.should.equal(false);
}

version (unittest)
{
	import std.json : parseJSON;
	import agentcore.crds.enums : McpTransport;

	private const McpServer[] tools = [
		McpServer("tools", McpTransport.http, "", null, "https://tools-mcp/mcp", "tools-mcp-auth"),
	];
}

@safe unittest
{
	// One step that re-enters the init binary against the CLI's user settings file:
	// the one scope gemini-cli loads for a uid-1000 $HOME. The servers ride a
	// positional argument as the `mcpServers` object, the credential as the `${NAME}`
	// reference gemini-cli expands, never a value.
	const steps = (new GeminiSetup).mcpSteps(tools);
	steps.length.should.equal(3);
	steps[0][0 .. 4].should.equal([initializerPath, "mcp-settings", "/agent/.gemini/settings.json", "mcpServers"]);
	const servers = parseJSON(steps[0][4]);
	servers["tools"]["httpUrl"].str.should.equal("https://tools-mcp/mcp");
	servers["tools"]["headers"]["Authorization"].str.should.equal("${TOOLS_MCP_AUTH}");
}

@safe unittest
{
	// No servers still writes: an empty object clears what a restored conversation
	// brought back from a run that had some.
	const steps = (new GeminiSetup).mcpSteps([]);
	steps.length.should.equal(3);
	steps[0][4].should.equal("{}");
}

@safe unittest
{
	// The experiments file is written on every run, servers or none, with exactly the
	// document gemini-cli reads through `GEMINI_EXP`: a 600 s request timeout.
	const steps = (new GeminiSetup).mcpSteps([]);
	steps[1][0 .. 2].should.equal(["bash", "-c"]);
	steps[1][$ - 2 .. $].should.equal([
		"/agent/.gemini/experiments.json",
		`{"flags":[{"flagId":45773134,"intValue":"600"}]}`,
	]);
}

@safe unittest
{
	// The bypass policy is written on every run, after a restored conversation, so a
	// stale copy never wins; only a bypass run's command names it (`GeminiAgent`).
	const steps = (new GeminiSetup).mcpSteps([]);
	steps[2][0 .. 2].should.equal(["bash", "-c"]);
	steps[2][$ - 2 .. $].should.equal([
		"/agent/.gemini/bypass-policy.toml",
		"[[rule]]\ntoolName = \"*\"\ndecision = \"allow\"\npriority = 100\nallowRedirection = true\n\n"
			~ "[[rule]]\ntoolName = \"ask_user\"\ndecision = \"deny\"\npriority = 200",
	]);
}

unittest // git diff prints the change when gemini-cli sets empty GIT_CONFIG pairs including diff.external, and the pair core.pager=cat survives
{
	const root = sandboxWithGemini("git-config");
	scope (exit)
		rmdirRecurse(root);
	symlink(findExecutable("git"), buildPath(root, "bin", "git"));
	foreach (step; (new GeminiSetup).installSteps)
		runInGeminiSandbox(root, step).status.should.equal(0);

	const repo = buildPath(root, "repo");
	mkdirRecurse(repo);
	const realGit = ["git", "-c", "user.name=tester", "-c", "user.email=tester@example.com"];
	execute(realGit ~ ["init", "-q"], null, Config.none, size_t.max, repo).status.should.equal(0);
	write(buildPath(repo, "tracked.txt"), "before\n");
	execute(realGit ~ ["add", "tracked.txt"], null, Config.none, size_t.max, repo).status.should.equal(0);
	execute(realGit ~ ["commit", "-q", "-m", "first"], null, Config.none, size_t.max, repo).status.should.equal(0);
	write(buildPath(repo, "tracked.txt"), "after\n");

	const home = buildPath(root, "home");
	string[string] geminiEnv = [
		"HOME": home,
		"PATH": buildPath(home, ".local", "bin") ~ ":" ~ buildPath(root, "bin"),
		"GIT_CONFIG_COUNT": "8",
		"GIT_CONFIG_GLOBAL": "/dev/null",
		"GIT_CONFIG_SYSTEM": "/dev/null",
		"GIT_CONFIG_NOSYSTEM": "1",
	];
	const pairs = [["credential.helper", ""], ["core.fsmonitor", ""], ["core.hooksPath", ""], ["core.sshCommand", ""],
		["core.pager", "cat"], ["core.editor", ""], ["sequence.editor", ""], ["diff.external", ""]];
	foreach (index, pair; pairs)
	{
		geminiEnv["GIT_CONFIG_KEY_" ~ index.to!string] = pair[0];
		geminiEnv["GIT_CONFIG_VALUE_" ~ index.to!string] = pair[1];
	}

	const diff = execute(["bash", "-c", "git diff"], geminiEnv, Config.newEnv, size_t.max, repo);
	const pager = execute(["bash", "-c", "git config --get core.pager"], geminiEnv, Config.newEnv, size_t.max, repo);

	[diff.status == 0 ? "diff ok" : "diff failed", diff.output.canFind("-before\n+after\n") ? "shows change" : "no change shown",
		pager.output]
		.should.equal(["diff ok", "shows change", "cat\n"]);
}

unittest // the git wrapper exits 127 with "git: command not found" when the image has no git
{
	const root = sandboxWithGemini("git-missing");
	scope (exit)
		rmdirRecurse(root);
	foreach (step; (new GeminiSetup).installSteps)
		runInGeminiSandbox(root, step).status.should.equal(0);

	const result = runInGeminiSandbox(root, ["bash", "-c", "git status"]);

	[result.status.to!string, result.output].should.equal(["127", "git: command not found\n"]);
}
