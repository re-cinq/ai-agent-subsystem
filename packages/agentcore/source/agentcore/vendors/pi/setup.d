module agentcore.vendors.pi.setup;

import std.algorithm.iteration : map;
import std.array : join;

import agentcore.core.env : anthropicFoundryApiKeyKey, anthropicFoundryBaseUrlKey, azureOpenAiApiKeyKey,
	azureOpenAiBaseUrlKey, envProvider, foundryProvider;
import agentcore.crds.mcp_server : McpServer;
import agentcore.kube.bundle : initializerPath, piMcpSettingsPath;
import agentcore.vendors.base.foundry_script : azureKeyHeaderGuard, foundryProviderGuard;
import agentcore.vendors.base.setup : AgentSetup, McpSettings, ProviderSettings;
import agentcore.vendors.pi.mcp : piMcpServersJson;

/// The Pi release a run installs unless the operator picks another. Pinned; raise it
/// together with the checksums in `piPackages`.
enum piCliVersion = "1.10.0";

/// One architecture's Pi release package: the `uname -m` it serves, the release
/// target it names, and the SHA-256 of its `pi-<target>.tar.gz`.
struct PiPackage
{
	string machine;
	string target;
	string sha256;
}

/// The glibc packages of `piCliVersion`. The binary links libc.so.6 dynamically, so a
/// musl (Alpine) Station image cannot run it.
immutable PiPackage[] piPackages = [
	PiPackage("x86_64", "linux-x64", "9d3ab63c88f9974b74526b206592f50b2ef6e5858a5016d174a0234b28a6bd82"),
	PiPackage("aarch64", "linux-arm64", "8a481b3a167f8442813e2263b1f6025a99480ac39b1d02f841b4627a8b2aaaba"),
];

/// Install Pi's standalone release build (no Node runtime needed). The step picks the
/// package for the pod's architecture, verifies its SHA-256 before extracting anything
/// (against the pin for `piCliVersion`, else against the release's own `SHA256SUMS`),
/// unpacks it under `~/.local/share/pi/<version>-<target>` and links `pi` into
/// `~/.local/bin`. The whole `pi/` directory is kept because the binary reads sibling
/// assets. Any failure leaves nothing installed. Guarded by `command -v` so a pre-baked
/// CLI or an init-container retry is a no-op.
final class PiSetup : AgentSetup, McpSettings, ProviderSettings
{
	private const(PiPackage)[] packages;
	private string cliVersion;

	/// `packages` are the per-architecture archives the step may install, of release
	/// `cliVersion`.
	this(in PiPackage[] packages = piPackages, string cliVersion = piCliVersion) @safe
	{
		this.packages = packages;
		this.cliVersion = cliVersion;
	}

	/// Pi reads MCP servers from `mcpServers` in `~/.pi/agent/mcp.json`. Emitted for every
	/// Pi run, servers or none, so a continued conversation drops servers of a previous run.
	override string[][] mcpSteps(in McpServer[] servers) const @safe
	{
		return [[initializerPath, "mcp-settings", piMcpSettingsPath, "mcpServers", piMcpServersJson(servers)]];
	}

	/// Point Pi's `anthropic` and `openai` providers at Foundry through
	/// `~/.pi/agent/models.json`: `anthropic` at `ANTHROPIC_FOUNDRY_BASE_URL` and `openai`
	/// at `AZURE_OPENAI_BASE_URL`, each only when its URL is set. Keys stay env references:
	/// `apiKey` holds the variable's name as `$NAME`, which Pi resolves at run time, so no
	/// secret reaches the file. With `AZURE_OPENAI_API_KEY_HEADER` set, `openai` also sends
	/// the key in that header. A header that is not a header name, or a URL with a quote, a
	/// backslash or a control character, fails the step and writes nothing, which keeps the
	/// JSON well-formed. `pi/azure/<deployment>` needs no file: Pi's azure provider reads
	/// `AZURE_OPENAI_BASE_URL` and `AZURE_OPENAI_API_KEY` itself. The new file is built beside
	/// the old and renamed over it, so a failure leaves the old one whole.
	override string[][] providerSteps() const @safe
	{
		return [[
			"bash", "-euo", "pipefail", "-c",
			foundryProviderGuard ~ `
[ -n "${` ~ anthropicFoundryBaseUrlKey ~ `:-}${` ~ azureOpenAiBaseUrlKey ~ `:-}" ] || {
  echo "` ~ envProvider ~ `=` ~ foundryProvider ~ ` needs ` ~ anthropicFoundryBaseUrlKey ~ ` or ` ~ azureOpenAiBaseUrlKey ~ ` in agent-secrets" >&2
  exit 1
}
` ~ azureKeyHeaderGuard ~ `
for url_key in ` ~ anthropicFoundryBaseUrlKey ~ ` ` ~ azureOpenAiBaseUrlKey ~ `; do
  case "${!url_key:-}" in
    *'"'*|*\\*|*[[:cntrl:]]*)
      echo "$url_key in agent-secrets is not a URL Pi can take" >&2
      exit 1
      ;;
  esac
done
providers=
if [ -n "${` ~ anthropicFoundryBaseUrlKey ~ `:-}" ]; then
  providers='"anthropic":{"baseUrl":"'"$` ~ anthropicFoundryBaseUrlKey ~ `"'","apiKey":"$` ~ anthropicFoundryApiKeyKey ~ `"}'
fi
if [ -n "${` ~ azureOpenAiBaseUrlKey ~ `:-}" ]; then
  headers=
  [ -z "$key_header" ] || headers=',"headers":{"'"$key_header"'":"$` ~ azureOpenAiApiKeyKey ~ `"}'
  [ -z "$providers" ] || providers="$providers,"
  providers="$providers"'"openai":{"baseUrl":"'"$` ~ azureOpenAiBaseUrlKey ~ `"'","apiKey":"$` ~ azureOpenAiApiKeyKey ~ `"'"$headers"'}'
fi
mkdir -p "$HOME/.pi/agent"
models="$HOME/.pi/agent/models.json"
printf '%s\n' '{"providers":{'"$providers"'}}' > "$models.new"
mv "$models.new" "$models"`,
		]];
	}

	override string name() const @safe
	{
		return "pi";
	}

	override string[] requires() const @safe
	{
		return ["bash", "curl", "tar", "sha256sum"];
	}

	override string[][] installSteps() const @safe
	{
		const architectures = packages
			.map!(p => "\n  " ~ p.machine ~ ") target=" ~ p.target ~ " sha256=" ~ p.sha256 ~ " ;;")
			.join;
		return [[
			"bash", "-euo", "pipefail", "-c",
			`command -v pi >/dev/null 2>&1 && exit 0
fail() { rm -f "$archive"; echo "Pi CLI ` ~ cliVersion ~ `: $1" >&2; exit 1; }
case "$(uname -m)" in` ~ architectures ~ `
  *) echo "no Pi CLI package for $(uname -m)" >&2; exit 1 ;;
esac
share="$HOME/.local/share/pi"
release="$share/` ~ cliVersion ~ `-$target"
archive="$release.tar.gz"` ~ checksumFromRelease ~ `
mkdir -p "$share" "$HOME/.local/bin"
curl -fsSL -o "$archive" "https://github.com/earendil-works/pi/releases/download/v` ~ cliVersion ~ `/pi-$target.tar.gz" || fail "download failed"
echo "$sha256  $archive" | sha256sum -c - >/dev/null || fail "download does not match its checksum"
mkdir -p "$release"
tar -xzf "$archive" -C "$release"
rm -f "$archive"
ln -sf "$release/pi/pi" "$HOME/.local/bin/pi"`,
		]];
	}

	/// The step lines that replace the compiled hash with the one the release's own
	/// `SHA256SUMS` lists for `$target`; none for the compiled version, whose hash is
	/// pinned. The line is matched on the exact file name, since the list also holds
	/// `pi-<version>-source.tar.gz` and the other targets.
	private string checksumFromRelease() const @safe
	{
		if (cliVersion == piCliVersion)
			return "";
		return `
sums=$(curl -fsSL "https://github.com/earendil-works/pi/releases/download/v` ~ cliVersion ~ `/SHA256SUMS") || fail "cannot fetch SHA256SUMS"
sha256=$(printf '%s\n' "$sums" | grep " pi-$target\.tar\.gz\$" | cut -d' ' -f1 | head -n 1 || true)
printf '%s' "$sha256" | grep -qx '[0-9a-f]\{64\}' || fail "SHA256SUMS lists no hash for pi-$target.tar.gz"`;
	}
}

version (unittest)
{
	import fluent.asserts;
	import std.algorithm : all, any, canFind, sort;
	import std.array : array, replace, replicate;
	import std.conv : to;
	import std.file : SpanMode, dirEntries, exists, mkdirRecurse, readText, rmdirRecurse, write;
	import std.path : baseName, buildPath, dirName;
	import std.process : execute;
	import std.string : splitLines, strip;

	import agentcore.vendors.release_sandbox;

	/// A pod whose release host serves a fake Pi package holding `pi/pi` and `pi/sibling.txt`.
	Sandbox sandbox(string name, string machine)
	{
		return releaseSandbox("pi", name, machine, [
			PackageFile("pi/pi", "#!/bin/sh\necho 'pi 9.9.9'\n", true),
			PackageFile("pi/sibling.txt", "needed beside pi\n", false),
		]);
	}

	void serveChecksums(in Sandbox box, string cliVersion, string document)
	{
		serve(box, "https://github.com/earendil-works/pi/releases/download/v" ~ cliVersion ~ "/SHA256SUMS", document);
	}

	string modelsPath(in Sandbox box)
	{
		return buildPath(box.home, ".pi", "agent", "models.json");
	}

	string[] providerOutcome(in Sandbox box, const string[string] podEnv)
	{
		const result = runIn(box, (new PiSetup).providerSteps[0], podEnv);
		return [
			result.output.strip,
			result.status != 0 ? "fails" : "succeeds",
			modelsPath(box).exists ? "writes models" : "writes no models",
		];
	}
}

unittest // x86_64 pod installs the pinned x64 package as ~/.local/bin/pi
{
	auto box = sandbox("x86_64", "x86_64");
	scope (exit)
		rmdirRecurse(box.root);

	const setup = new PiSetup([PiPackage("x86_64", "linux-x64", box.packageSha256)], piCliVersion);
	setup.installSteps.length.should.equal(1);
	const result = runIn(box, setup.installSteps[0]);

	const link = buildPath(box.home, ".local", "bin", "pi");
	const installed = execute(["readlink", "-f", link]).output.strip;
	[result.status.to!string, installed, buildPath(dirName(installed), "sibling.txt").exists.to!string].should.equal([
		"0",
		buildPath(box.home, ".local", "share", "pi", "1.10.0-linux-x64", "pi", "pi"),
		"true",
	]);
}

unittest // aarch64 pod installs the pinned arm64 package as ~/.local/bin/pi
{
	auto box = sandbox("aarch64", "aarch64");
	scope (exit)
		rmdirRecurse(box.root);

	const setup = new PiSetup([PiPackage("aarch64", "linux-arm64", box.packageSha256)], piCliVersion);
	const result = runIn(box, setup.installSteps[0]);

	const installed = execute(["readlink", "-f", buildPath(box.home, ".local", "bin", "pi")]).output.strip;
	[result.status.to!string, installed].should.equal([
		"0",
		buildPath(box.home, ".local", "share", "pi", "1.10.0-linux-arm64", "pi", "pi"),
	]);
}

unittest // package whose sha256 differs from the pin fails the step and leaves nothing installed
{
	auto box = sandbox("tampered", "x86_64");
	scope (exit)
		rmdirRecurse(box.root);

	const setup = new PiSetup([PiPackage("x86_64", "linux-x64", "e".replicate(64))], piCliVersion);
	const result = runIn(box, setup.installSteps[0]);

	const share = buildPath(box.home, ".local", "share", "pi");
	[
		(result.status != 0).to!string,
		buildPath(box.home, ".local", "bin", "pi").exists.to!string,
		dirEntries(share, SpanMode.shallow).map!(entry => entry.name.baseName).array.join(","),
	].should.equal(["true", "false", ""]);
}

unittest // riscv64 pod fails the step naming the missing package, without downloading
{
	auto box = sandbox("riscv64", "riscv64");
	scope (exit)
		rmdirRecurse(box.root);

	const result = runIn(box, (new PiSetup).installSteps[0]);

	[(result.status != 0).to!string, result.output.strip, box.curlLog.exists.to!string].should.equal([
		"true",
		"no Pi CLI package for riscv64",
		"false",
	]);
}

unittest // pi already on PATH is neither downloaded nor linked
{
	auto box = sandbox("present", "x86_64");
	scope (exit)
		rmdirRecurse(box.root);
	writeExecutable(buildPath(box.bin, "pi"), "#!/bin/sh\necho 'pi 1.0.0'\n");

	const result = runIn(box, (new PiSetup).installSteps[0]);

	[
		result.status.to!string,
		box.curlLog.exists.to!string,
		buildPath(box.home, ".local", "bin", "pi").exists.to!string,
	].should.equal(["0", "false", "false"]);
}

unittest // pi 1.9.0 installs when SHA256SUMS lists the download's hash for pi-linux-x64.tar.gz, whatever the pinned hash
{
	auto box = sandbox("other-version", "x86_64");
	scope (exit)
		rmdirRecurse(box.root);
	const decoy = "d".replicate(64);
	serveChecksums(box, "1.9.0",
		decoy ~ "  pi-linux-arm64.tar.gz\n"
		~ box.packageSha256 ~ "  pi-linux-x64.tar.gz\n"
		~ decoy ~ "  pi-1.9.0-source.tar.gz\n");

	const setup = new PiSetup([PiPackage("x86_64", "linux-x64", "e".replicate(64))], "1.9.0");
	const result = runIn(box, setup.installSteps[0]);

	const installed = execute(["readlink", "-f", buildPath(box.home, ".local", "bin", "pi")]).output.strip;
	[result.status.to!string, installed].should.equal([
		"0",
		buildPath(box.home, ".local", "share", "pi", "1.9.0-linux-x64", "pi", "pi"),
	]);
}

unittest // pi 1.9.0 installs nothing when SHA256SUMS differs from the download, is missing, or has no exact pi-linux-x64.tar.gz entry
{
	const wrong = "d".replicate(64);
	const documents = [
		"differing hash": wrong ~ "  pi-linux-x64.tar.gz\n",
		"no exact entry": "%s  pi-1.9.0-linux-x64.tar.gz\n%s  xpi-linux-x64.tar.gz\n",
		"missing document": "",
	];

	string[] outcomes;
	foreach (reason, document; documents)
	{
		auto box = sandbox("refused-" ~ reason.replace(" ", "-"), "x86_64");
		scope (exit)
			rmdirRecurse(box.root);
		if (document.length)
			serveChecksums(box, "1.9.0", document.replace("%s", box.packageSha256));

		const setup = new PiSetup([PiPackage("x86_64", "linux-x64", "e".replicate(64))], "1.9.0");
		const result = runIn(box, setup.installSteps[0]);

		const share = buildPath(box.home, ".local", "share", "pi");
		const leftovers = share.exists ? dirEntries(share, SpanMode.shallow).map!(entry => entry.name.baseName).array : [];
		outcomes ~= [reason, result.status != 0 ? "fails" : "succeeds",
			buildPath(box.home, ".local", "bin", "pi").exists ? "linked" : "not linked",
			leftovers.join(",")].join("|");
	}

	outcomes.sort.array.should.equal([
		"differing hash|fails|not linked|",
		"missing document|fails|not linked|",
		"no exact entry|fails|not linked|",
	]);
}

unittest // the default pi version fetches only its package, no SHA256SUMS
{
	auto box = sandbox("default-no-sums", "x86_64");
	scope (exit)
		rmdirRecurse(box.root);

	const setup = new PiSetup([PiPackage("x86_64", "linux-x64", box.packageSha256)], piCliVersion);
	runIn(box, setup.installSteps[0]).status.should.equal(0);

	const calls = readText(box.curlLog).strip.splitLines;
	[calls.length.to!string, calls.all!(call => call.canFind("pi-linux-x64.tar.gz")).to!string,
		calls.any!(call => call.canFind("SHA256SUMS")).to!string].should.equal(["1", "true", "false"]);
}

unittest // foundry provider steps write the anthropic and openai blocks into ~/.pi/agent/models.json with key env references, no key values
{
	import agentcore.vendors.base.setup : ProviderSettings;

	auto box = sandbox("foundry", "x86_64");
	scope (exit)
		rmdirRecurse(box.root);
	const podEnv = [
		"AGENT_PROVIDER": "foundry",
		"ANTHROPIC_FOUNDRY_BASE_URL": "https://my-foundry.services.ai.azure.com/anthropic",
		"AZURE_OPENAI_BASE_URL": "https://my-foundry.openai.azure.com/openai/v1",
		"AZURE_OPENAI_API_KEY": "sk-test-value",
	];

	const settings = cast(const(ProviderSettings)) new PiSetup;
	(settings !is null).should.equal(true);
	settings.providerSteps.length.should.equal(1);
	runIn(box, settings.providerSteps[0], podEnv.dup).status.should.equal(0);

	const models = readText(buildPath(box.home, ".pi", "agent", "models.json"));
	models.should.equal(
		`{"providers":{"anthropic":{"baseUrl":"https://my-foundry.services.ai.azure.com/anthropic","apiKey":"$ANTHROPIC_FOUNDRY_API_KEY"},`
		~ `"openai":{"baseUrl":"https://my-foundry.openai.azure.com/openai/v1","apiKey":"$AZURE_OPENAI_API_KEY"}}}` ~ "\n");
	models.canFind("sk-test-value").should.equal(false);
}

unittest // provider step succeeds and writes no models.json when the pod has no AGENT_PROVIDER
{
	auto box = sandbox("pi-unswitched", "x86_64");
	scope (exit)
		rmdirRecurse(box.root);

	providerOutcome(box, null).should.equal(["", "succeeds", "writes no models"]);
}

unittest // AGENT_PROVIDER bedrock fails the provider step with the supported list and writes no models.json
{
	auto box = sandbox("pi-unsupported", "x86_64");
	scope (exit)
		rmdirRecurse(box.root);

	providerOutcome(box, ["AGENT_PROVIDER": "bedrock"]).should.equal([
		"unsupported AGENT_PROVIDER 'bedrock' (supported: foundry)",
		"fails",
		"writes no models",
	]);
}

unittest // AGENT_PROVIDER foundry with neither base URL fails naming both variables and writes no models.json
{
	auto box = sandbox("pi-missing-urls", "x86_64");
	scope (exit)
		rmdirRecurse(box.root);

	providerOutcome(box, ["AGENT_PROVIDER": "foundry"]).should.equal([
		"AGENT_PROVIDER=foundry needs ANTHROPIC_FOUNDRY_BASE_URL or AZURE_OPENAI_BASE_URL in agent-secrets",
		"fails",
		"writes no models",
	]);
}

unittest // only AZURE_OPENAI_BASE_URL writes just the openai entry
{
	auto box = sandbox("pi-openai-only", "x86_64");
	scope (exit)
		rmdirRecurse(box.root);
	const podEnv = [
		"AGENT_PROVIDER": "foundry",
		"AZURE_OPENAI_BASE_URL": "https://my-foundry.openai.azure.com/openai/v1",
	];

	[providerOutcome(box, podEnv)[1], readText(modelsPath(box))].should.equal([
		"succeeds",
		`{"providers":{"openai":{"baseUrl":"https://my-foundry.openai.azure.com/openai/v1","apiKey":"$AZURE_OPENAI_API_KEY"}}}` ~ "\n",
	]);
}

unittest // AZURE_OPENAI_API_KEY_HEADER Ocp-Apim-Subscription-Key adds that header to the openai entry
{
	auto box = sandbox("pi-key-header", "x86_64");
	scope (exit)
		rmdirRecurse(box.root);
	const podEnv = [
		"AGENT_PROVIDER": "foundry",
		"AZURE_OPENAI_BASE_URL": "https://my-foundry.openai.azure.com/openai/v1",
		"AZURE_OPENAI_API_KEY_HEADER": "Ocp-Apim-Subscription-Key",
	];

	[providerOutcome(box, podEnv)[1], readText(modelsPath(box))].should.equal([
		"succeeds",
		`{"providers":{"openai":{"baseUrl":"https://my-foundry.openai.azure.com/openai/v1","apiKey":"$AZURE_OPENAI_API_KEY",`
			~ `"headers":{"Ocp-Apim-Subscription-Key":"$AZURE_OPENAI_API_KEY"}}}}` ~ "\n",
	]);
}

unittest // AZURE_OPENAI_API_KEY_HEADER "bad header" fails the step and writes no models.json
{
	auto box = sandbox("pi-bad-header", "x86_64");
	scope (exit)
		rmdirRecurse(box.root);
	const podEnv = [
		"AGENT_PROVIDER": "foundry",
		"AZURE_OPENAI_BASE_URL": "https://my-foundry.openai.azure.com/openai/v1",
		"AZURE_OPENAI_API_KEY_HEADER": "bad header",
	];

	providerOutcome(box, podEnv).should.equal([
		"AZURE_OPENAI_API_KEY_HEADER in agent-secrets is not an HTTP header name",
		"fails",
		"writes no models",
	]);
}

unittest // ANTHROPIC_FOUNDRY_BASE_URL with a double quote fails the step and writes no models.json
{
	auto box = sandbox("pi-quoted-url", "x86_64");
	scope (exit)
		rmdirRecurse(box.root);
	const podEnv = [
		"AGENT_PROVIDER": "foundry",
		"ANTHROPIC_FOUNDRY_BASE_URL": "https://my-foundry.services.ai.azure.com/\"anthropic",
	];

	providerOutcome(box, podEnv).should.equal([
		"ANTHROPIC_FOUNDRY_BASE_URL in agent-secrets is not a URL Pi can take",
		"fails",
		"writes no models",
	]);
}

unittest // an existing models.json with other content is replaced by the step's content
{
	auto box = sandbox("pi-existing-models", "x86_64");
	scope (exit)
		rmdirRecurse(box.root);
	mkdirRecurse(dirName(modelsPath(box)));
	write(modelsPath(box), `{"providers":{"ollama":{"baseUrl":"http://localhost:11434"}}}` ~ "\n");
	const podEnv = [
		"AGENT_PROVIDER": "foundry",
		"AZURE_OPENAI_BASE_URL": "https://my-foundry.openai.azure.com/openai/v1",
	];

	[providerOutcome(box, podEnv)[1], readText(modelsPath(box))].should.equal([
		"succeeds",
		`{"providers":{"openai":{"baseUrl":"https://my-foundry.openai.azure.com/openai/v1","apiKey":"$AZURE_OPENAI_API_KEY"}}}` ~ "\n",
	]);
}
