module agentcore.vendors.cliversion;

import std.algorithm.searching : all, canFind;
import std.ascii : isAlphaNum, isDigit;
import std.array : empty, split;
import std.string : indexOf;

/// The ConfigMap an operator publishes the agent CLI versions in, one `<vendor>-cli` key
/// per vendor. A missing ConfigMap or key leaves the init on its compiled version.
enum cliVersionsConfigMapName = "agent-subsystem-versions";

/// OpenCode's installer takes no version for the newest release; the others always
/// need one.
enum latestCliVersion = "latest";

/// The key of `vendor`'s version in the versions ConfigMap.
string cliVersionKey(string vendor) @safe pure nothrow
{
	return vendor ~ "-cli";
}

/// Why `cliVersion` cannot be installed for `vendor`, or "" when it can (an empty version
/// means the compiled one). Strict, because the version is spliced into a shell step the
/// init runs as root: only digits and ASCII alphanumerics survive. Checked by hand over
/// the whole string, since a regex `$` can match before a trailing newline.
string cliVersionViolation(string vendor, string cliVersion) @safe
{
	const acceptsLatest = vendor == "opencode";
	if (vendor == "exec" || cliVersion.empty || (acceptsLatest && cliVersion == latestCliVersion)
		|| isReleaseVersion(cliVersion))
		return "";
	return cliVersionsConfigMapName ~ " key " ~ cliVersionKey(vendor) ~ " holds '" ~ cliVersion
		~ "', which is not a version like 1.2.3" ~ (acceptsLatest ? " or " ~ latestCliVersion : "");
}

/// `1.2.3`, optionally followed by a `-` and a pre-release such as `alpha.1`.
private bool isReleaseVersion(string cliVersion) @safe
{
	const dash = cliVersion.indexOf('-');
	const release = dash < 0 ? cliVersion : cliVersion[0 .. dash];
	const preRelease = dash < 0 ? "x" : cliVersion[dash + 1 .. $];
	const numbers = release.split('.');
	return numbers.length == 3 && numbers.all!(number => !number.empty && number.all!isDigit)
		&& !preRelease.empty && preRelease.all!(letter => letter.isAlphaNum || letter == '.');
}

version (unittest) import fluent.asserts;

@safe unittest // versions 2.1.311, 0.168.0-alpha.1, an empty one, latest for opencode and any exec version have no violation
{
	const usable = [
		["claude", "2.1.311"],
		["codex", "0.168.0-alpha.1"],
		["gemini", ""],
		["opencode", "latest"],
		["opencode", "1.0.180"],
		["exec", "latest"],
	];

	foreach (vendorAndVersion; usable)
		cliVersionViolation(vendorAndVersion[0], vendorAndVersion[1]).should.equal("");
}

@safe unittest // latest for claude, codex and gemini and malformed or shell-carrying versions are violations
{
	const refused = [
		["claude", "latest"],
		["codex", "latest"],
		["gemini", "latest"],
		["claude", "v1.2.3"],
		["codex", "1.2"],
		["gemini", "^1.2.3"],
		["claude", "1.2.3-"],
		["codex", "1.0.0; rm -rf /"],
		["gemini", "1.0.0\nrm"],
		["opencode", "$(id)"],
		["opencode", "1.0.0 "],
	];

	foreach (vendorAndVersion; refused)
		(cliVersionViolation(vendorAndVersion[0], vendorAndVersion[1]) != "")
			.should.equal(true);
}

@safe unittest // the message for codex latest names the ConfigMap key, the value and the accepted form
{
	cliVersionViolation("codex", "latest").should.equal(
		"agent-subsystem-versions key codex-cli holds 'latest', which is not a version like 1.2.3");
}

@safe unittest // the message for opencode v1.2.3 also offers latest
{
	cliVersionViolation("opencode", "v1.2.3").should.equal(
		"agent-subsystem-versions key opencode-cli holds 'v1.2.3', which is not a version like 1.2.3 or latest");
}
