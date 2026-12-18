/// A throwaway pod for the tests of the vendors that install a CLI from a GitHub release
/// package (Codex, Pi). Compiled into unittest builds only.
module agentcore.vendors.release_sandbox;

version (unittest)
{
	import fluent.asserts;
	import std.algorithm.iteration : map, uniq;
	import std.array : array, replace;
	import std.conv : octal;
	import std.digest : LetterCase, toHexString;
	import std.digest.sha : sha256Of;
	import std.file : exists, mkdirRecurse, read, rmdirRecurse, setAttributes, symlink, tempDir, write;
	import std.path : buildPath, dirName, pathSplitter;
	import std.process : Config, execute;

	import agentcore.core.exec : findExecutable;

	/// An empty HOME and a `bin` that is the whole PATH: the tools an install step may
	/// use, a `uname` reporting the pod's machine, and a stand-in `curl` that logs its
	/// calls and plays the release host.
	struct Sandbox
	{
		string root;
		string home;
		string bin;
		string curlLog;
		string packageSha256;
	}

	/// One file of the fake release package, at `path` inside the archive.
	struct PackageFile
	{
		string path;
		string content;
		bool executable;
	}

	immutable podTools = ["bash", "sh", "mkdir", "tar", "gzip", "sha256sum", "sha512sum", "ln", "rm", "cp", "cat", "mv",
		"grep", "tr", "cut", "head", "base64", "od", "sed", "dirname", "basename", "mktemp", "readlink"];

	void writeExecutable(string path, string script)
	{
		write(path, script);
		setAttributes(path, octal!755);
	}

	/// A pod in `tempDir/agentcore-<vendor>-setup-<name>` whose release host serves
	/// `files` as the `.tar.gz` package of any URL. Other URLs are served from `serve`,
	/// and any URL without a document is a 404 like `curl -f` sees.
	Sandbox releaseSandbox(string vendor, string name, string machine, in PackageFile[] files)
	{
		Sandbox box;
		box.root = buildPath(tempDir, "agentcore-" ~ vendor ~ "-setup-" ~ name);
		if (box.root.exists)
			rmdirRecurse(box.root);
		box.home = buildPath(box.root, "home");
		box.bin = buildPath(box.root, "bin");
		box.curlLog = buildPath(box.root, "curl.log");
		mkdirRecurse(box.home);
		mkdirRecurse(box.bin);

		foreach (tool; podTools)
			symlink(findExecutable(tool), buildPath(box.bin, tool));
		writeExecutable(buildPath(box.bin, "uname"), "#!/bin/sh\necho " ~ machine ~ "\n");

		const package_ = buildPath(box.root, "package");
		foreach (file; files)
		{
			const target = buildPath(package_, file.path);
			mkdirRecurse(dirName(target));
			if (file.executable)
				writeExecutable(target, file.content);
			else
				write(target, file.content);
		}
		const archive = buildPath(box.root, vendor ~ "-package.tar.gz");
		const entries = files.map!(file => file.path.pathSplitter.front).uniq.array;
		execute(["tar", "-czf", archive, "-C", package_] ~ entries).status.should.equal(0);
		box.packageSha256 = sha256Of(cast(const(ubyte)[]) read(archive)).toHexString!(LetterCase.lower).idup;

		writeExecutable(buildPath(box.bin, "curl"), "#!/bin/sh\necho \"$@\" >> '" ~ box.curlLog ~ `'
out=
url=
while [ $# -gt 0 ]; do
	case "$1" in
		-o) out="$2"; shift ;;
		http*) url="$1" ;;
	esac
	shift
done
file='` ~ buildPath(box.root, "serve") ~ `'/"$(echo "$url" | tr '/:' '__')"
case "$url" in
	*.tar.gz) [ -f "$file" ] || file='` ~ archive ~ `' ;;
esac
[ -f "$file" ] || exit 22
if [ -n "$out" ]; then cp "$file" "$out"; else cat "$file"; fi
`);
		return box;
	}

	/// Make the stand-in release host answer `url` with `document`.
	void serve(in Sandbox box, string url, string document)
	{
		const dir = buildPath(box.root, "serve");
		mkdirRecurse(dir);
		write(buildPath(dir, url.replace("/", "_").replace(":", "_")), document);
	}

	/// Run one install step inside `box`, with the pod's PATH (the CLI's install dir
	/// in HOME first) and nothing from the host's environment.
	auto runIn(in Sandbox box, string[] step, const string[string] podEnv = null)
	{
		const path = buildPath(box.home, ".local", "bin") ~ ":" ~ box.bin;
		string[string] env = ["HOME": box.home, "PATH": path];
		foreach (name, value; podEnv)
			env[name] = value;
		return execute(step, env, Config.newEnv);
	}
}
