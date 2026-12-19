/// Helpers for the tests that read the recorded CLI event streams. Compiled into unittest builds only.
module agentcore.output.test_recording;

version (unittest)
{
	import std.algorithm.searching : find;
	import std.string : splitLines;

	import vibe.data.json : parseJsonString;

	/// The first line of a recorded JSONL stream whose `type` is `type`.
	string firstLineOfType(string recorded, string type)
	{
		return recorded.splitLines.find!(line => parseJsonString(line)["type"].get!string == type)[0];
	}
}
