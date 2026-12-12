module app;

// Supervisor integration tests. Spawns the real `ai-agent-supervisor` binary
// against the `ai-agent-mock` binary and asserts on its observable behaviour:
//   - streaming + exit-code passthrough
//   - stdout carries the BARE event lines (pod logs / status.output are the
//     station contract's own stream); source-id attribution rides only on
//     sink deliveries
//   - file + http sinks receive the (enriched) events
//   - all handled signals: SIGTERM + SIGINT forwarded, SIGPIPE ignored
//   - an agent crash surfaces as a non-zero exit
//   - a dead sink is logged and does not fail the run
//   - a slow sink still gets the terminal event; a hung one holds the pod only for
//     AGENT_SINK_FLUSH_MS
//   - robustness against an agent that leaves a child holding stdout open
//   - a wedged agent is force-stopped at the run deadline, still reporting a terminal
//     event, and the agent's stderr reaches the pod log tagged
//   - watched files are raised inline, or uploaded by reference to a local HTTP
//     fixture with the event carrying size + digest
//   - a conversation the agent CLI cannot resume (another vendor's, unreadable) costs
//     the run its earlier turns, not its result: the agent is started fresh
//   - realtime sessions take prompts over HTTP, on one stdin session or one process
//     per turn, and end on idle, close, SIGTERM or the deadline
//
//   usage: ai-agent-itest <supervisor-bin> <mock-bin>

import std.algorithm.iteration : filter;
import std.algorithm.searching : any, canFind, count, startsWith;
import std.array : array;
import std.conv : to;
import std.file : exists, mkdirRecurse, readText, remove, rmdirRecurse, tempDir, write;
import std.path : buildPath, dirName;
import std.process : execute, executeShell, pipeProcess, ProcessPipes, Redirect, wait;
import std.socket;
import std.stdio : stderr, writeln;
import std.string : indexOf, splitLines, strip, toLower;

import core.sys.posix.signal : kill, SIGINT, SIGPIPE, SIGTERM;
import core.thread : Thread;
import core.time : Duration, msecs, MonoTime, seconds;

private int failures = 0;
private string supervisor;
private string mock;

private void check(string name, bool ok)
{
	writeln(ok ? "  PASS  " : "  FAIL  ", name);
	if (!ok)
		failures++;
}

private struct Result
{
	int code;
	string[] lines;
	string err;
}

/// How long a test waits for a POST it expects — generous beside the sub-second
/// reality, and bounded on purpose. A bare `accept()` turns a supervisor that never
/// posts into a test that never ends: one such case wedged CI for six hours and
/// reported nothing. A delivery that does not arrive has to FAIL a check.
private enum postDeadline = 30.seconds;

/// The next connection, or null if none arrives before the deadline.
private Socket acceptWithin(Socket listener, Duration deadline = postDeadline)
{
	auto readable = new SocketSet(1);
	readable.add(listener);
	return Socket.select(readable, null, null, deadline) > 0 ? listener.accept() : null;
}

/// A listener on a loopback port the kernel picks, so the itest never collides with
/// another process or a parallel run holding a fixed one (#127).
private Socket listenLocal(out ushort port)
{
	auto listener = new TcpSocket();
	listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
	listener.listen(8);
	port = (cast(InternetAddress) listener.localAddress).port;
	return listener;
}

/// A free loopback port for a server the supervisor opens itself.
private ushort freePort()
{
	ushort port;
	listenLocal(port).close();
	return port;
}

/// The identity the controller would inject; the supervisor stamps it onto
/// every event. Merged into every run so assertions can find the ids.
private string[string] withSource(string[string] extra)
{
	string[string] env = [
		"AGENT_NAME": "test-agent",
		"STATION_NAME": "test-station",
		"POD_NAME": "test-pod",
		"POD_NAMESPACE": "ai-agents",
	];
	foreach (k, v; extra)
		env[k] = v;
	return env;
}

/// Collect a running supervisor's stdout, stderr and exit code, draining the two pipes
/// CONCURRENTLY. Reading stdout to EOF first deadlocks the moment the supervisor's
/// stderr fills its pipe buffer: it blocks on that write, so stdout never reaches EOF
/// and neither stream ever completes. Harmless while the supervisor barely used stderr;
/// a real hang now that it forwards the agent's (#127).
private Result drain(ProcessPipes pipes)
{
	// ProcessPipes has scoped destruction and cannot be captured in a closure; the
	// stderr File itself is an ordinary refcounted handle and can.
	auto errPipe = pipes.stderr;
	string err;
	auto errReader = new Thread({
		foreach (line; errPipe.byLine)
			err ~= line.idup ~ "\n";
	});
	errReader.start();

	string[] lines;
	foreach (line; pipes.stdout.byLine)
		lines ~= line.idup;
	errReader.join();

	return Result(wait(pipes.pid), lines, err);
}

/// Run the supervisor against the mock; collect its stdout, stderr and exit code.
private Result run(string[string] extra)
{
	return drain(pipeProcess([supervisor, "--", mock], Redirect.stdout | Redirect.stderr,
			withSource(extra)));
}

/// Drive a signal-mode agent: wait for it to start, send `signals` to the
/// supervisor (pid 1 in a pod), then collect the rest of its output.
private Result signalRun(int[] signals)
{
	auto pipes = pipeProcess([supervisor, "--", mock], Redirect.stdout,
		withSource(["MOCK_MODE": "signal", "MOCK_EXIT": "42"]));
	string[] lines;
	foreach (line; pipes.stdout.byLine)
	{
		lines ~= line.idup;
		// Wait for the mock's own readiness marker, not the supervisor's `started`
		// lifecycle event (which precedes the agent) — else we'd signal too early.
		if (line.canFind(`"started":1`))
			break;
	}
	foreach (s; signals)
		kill(pipes.pid.processID, s);
	foreach (line; pipes.stdout.byLine)
		lines ~= line.idup;
	return Result(wait(pipes.pid), lines, "");
}

private bool emitted(string[] lines, string needle)
{
	return lines.any!(l => l.canFind(needle));
}

/// The agent's own output lines (each mock event carries an `"i":` counter),
/// excluding the supervisor's lifecycle events that now bracket the stream.
private size_t payloadCount(string[] lines)
{
	return lines.count!(l => l.canFind(`"i":`));
}

int main(string[] args)
{
	if (args.length < 3)
	{
		stderr.writeln("usage: ai-agent-itest <supervisor-bin> <mock-bin>");
		return 2;
	}
	supervisor = args[1];
	mock = args[2];

	streaming();
	lifecycleEvents();
	exitPassthrough();
	httpStatusExit();
	eventIds();
	fileSink();
	httpSink();
	selectedSink();
	signalForwarded();
	interruptForwarded();
	sigpipeIgnored();
	agentCrash();
	deadSinkLogs();
	deadSinkBurst();
	slowSinkGetsTerminalEvent();
	hungSinkReleasesAtFlushLimit();
	orphanRobustness();
	terminalShutdown();
	runDeadline();
	stderrForwarding();
	badArgv();
	unsupportedProvider();
	watchedFiles();
	watchedFileMissing();
	uploadedFile();
	uploadRejected();
	uploadRetried();
	uploadTooLarge();
	conversationSaved();
	conversationNotSaved();
	sessionAnnounced();
	conversationOfAnotherVendorStartsFresh();
	conversationOfSameVendorResumes();
	unusableConversationStartsFresh();
	resumedAgentFailureIsNotRetried();
	realtimeStdinTurns();
	realtimeAuthAndClose();
	realtimePerTurn();
	realtimeResumeWaits();
	realtimeSigterm();
	realtimeDeadline();
	realtimeNoContinuity();

	writeln(failures == 0 ? "ALL PASSED" : failures.to!string ~ " CHECK(S) FAILED");
	return failures == 0 ? 0 : 1;
}

private void streaming()
{
	writeln("streaming + exit code");
	auto r = run(["MOCK_LINES": "3", "MOCK_EXIT": "0"]);
	check("three events streamed", payloadCount(r.lines) == 3);
	check("payloads intact", emitted(r.lines, `"i":0`) && emitted(r.lines, `"i":2`));
	check("exit 0", r.code == 0);
}

/// The supervisor's lifecycle events mirror the init container's: a typed,
/// `kind`-tagged `agent`-phase stream a developer can hook the same way.
private void lifecycleEvents()
{
	writeln("supervisor raises agent lifecycle events");
	auto r = run(["MOCK_LINES": "1", "MOCK_EXIT": "0"]);
	check("lifecycle events tagged kind + agent phase",
		emitted(r.lines, `"kind":"lifecycle"`) && emitted(r.lines, `"phase":"agent"`));
	check("agent started event raised", emitted(r.lines, `"status":"started"`));
	check("agent succeeded event carries exit code",
		emitted(r.lines, `"status":"succeeded"`) && emitted(r.lines, `"exitCode":0`));
}

private void exitPassthrough()
{
	writeln("exit-code passthrough");
	auto r = run(["MOCK_LINES": "1", "MOCK_EXIT": "7"]);
	check("exit 7", r.code == 7);
	check("non-zero exit raises a failed lifecycle event with the code",
		emitted(r.lines, `"status":"failed"`) && emitted(r.lines, `"exitCode":7`));
}

/// gemini-cli exits with the HTTP status of the model API's refusal, 429 as 173.
private void httpStatusExit()
{
	writeln("an exit above 127 that no signal explains is the agent failing");
	auto r = run(["MOCK_LINES": "1", "MOCK_EXIT": "173"]);
	check("exit 1", r.code == 1);
	check("the failed lifecycle event carries exit 1", emitted(r.lines, `"status":"failed"`) && emitted(r.lines, `"exitCode":1`) && !emitted(r.lines, `"exitCode":173`));
}

private void eventIds()
{
	writeln("stdout events are bare; source ids ride only on sinks");
	auto r = run(["MOCK_LINES": "1"]);
	check("stdout event not stamped with agent id", !emitted(r.lines, `"agent":"test-agent"`));
	check("stdout event not stamped with pod id", !emitted(r.lines, `"pod":"test-pod"`));
	check("stdout event not wrapped in an envelope", !emitted(r.lines, `"event":`));
	check("payload forwarded bare", emitted(r.lines, `"i":0`));
}

private void fileSink()
{
	writeln("file sink");
	const path = buildPath(tempDir, "ai-agent-itest-sink.txt");
	if (exists(path))
		remove(path);
	auto r = run(["MOCK_LINES": "2", "AGENT_SINKS": `[{"type":"file","path":"` ~ path ~ `"}]`]);
	check("exit 0", r.code == 0);
	const content = exists(path) ? readText(path) : "";
	check("file sink received both events", content.canFind(`"i":0`) && content.canFind(`"i":1`));
	check("file sink events carry ids", content.canFind(`"agent":"test-agent"`));
	if (exists(path))
		remove(path);
}

private void httpSink()
{
	writeln("http sink notifications");
	ushort port;
	auto listener = listenLocal(port);

	auto pipes = pipeProcess([supervisor, "--", mock], Redirect.stdout,
		withSource(["MOCK_LINES": "3", "AGENT_NOTIFY_URL": "http://127.0.0.1:" ~ port.to!string ~ "/notify"]));

	// 5 posts: the `agent started` lifecycle event, the 3 agent outputs, then the
	// `agent succeeded` lifecycle event — the same stream the init container produces.
	string[] posts;
	foreach (_; 0 .. 5)
	{
		auto conn = acceptWithin(listener);
		if (conn is null)
			break;
		posts ~= readBody(conn);
		conn.send("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
		conn.close();
	}
	foreach (line; pipes.stdout.byLine)
	{
	}
	const code = wait(pipes.pid);
	listener.close();

	check("agent outputs and lifecycle events all notified", posts.length == 5);
	check("notification payloads intact", emitted(posts, `"i":0`) && emitted(posts, `"i":2`));
	check("lifecycle start + succeeded notified",
		emitted(posts, `"status":"started"`) && emitted(posts, `"exitCode":0`));
	check("notification carries agent id", emitted(posts, `"agent":"test-agent"`));
	check("exit 0", code == 0);
}

/// `AGENT_SELECT` narrows what reaches the sinks, never stdout: with a `result` selector
/// the sink gets the lifecycle events and the agent's result, not its other lines (#127).
private void selectedSink()
{
	writeln("output select filters sink delivery, not stdout");
	ushort port;
	auto listener = listenLocal(port);
	auto pipes = pipeProcess([supervisor, "--", mock], Redirect.stdout,
		withSource(["MOCK_MODE": "linger", "MOCK_LINES": "2", "AGENT_EXIT_GRACE_MS": "200",
			"AGENT_MODEL": "claude-sonnet-4-6", "AGENT_SELECT": `[{"event":"result"}]`,
			"AGENT_NOTIFY_URL": "http://127.0.0.1:" ~ port.to!string ~ "/notify"]));

	// started, the result, and the exit event: three posts, then nothing within the deadline.
	string[] posts;
	foreach (_; 0 .. 4)
	{
		auto conn = posts.length < 3 ? acceptWithin(listener) : acceptWithinShort(listener);
		if (conn is null)
			break;
		posts ~= readBody(conn);
		conn.send("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
		conn.close();
	}
	string[] lines;
	foreach (line; pipes.stdout.byLine)
		lines ~= line.idup;
	wait(pipes.pid);
	listener.close();

	check("stdout keeps the unselected lines", emitted(lines, `"i":0`) && emitted(lines, `"i":1`));
	check("the sink gets the result", emitted(posts, `"type":"result"`));
	check("the sink gets no unselected line", !emitted(posts, `"i":0`) && !emitted(posts, `"i":1`));
	check("the sink still gets the lifecycle events",
		emitted(posts, `"status":"started"`) && emitted(posts, `"exitCode"`));
}

/// The next connection within a short wait, for a check that none is coming.
private Socket acceptWithinShort(Socket listener)
{
	auto readable = new SocketSet(1);
	readable.add(listener);
	return Socket.select(readable, null, null, 2.seconds) > 0 ? listener.accept() : null;
}

private void signalForwarded()
{
	writeln("SIGTERM forwarded to agent");
	auto r = signalRun([SIGTERM]);
	check("agent received SIGTERM (15)", emitted(r.lines, `"signal":15`));
	check("exit is the agent's code (42)", r.code == 42);
}

private void interruptForwarded()
{
	writeln("SIGINT forwarded to agent");
	auto r = signalRun([SIGINT]);
	check("agent received SIGINT (2)", emitted(r.lines, `"signal":2`));
	check("exit is the agent's code (42)", r.code == 42);
}

private void sigpipeIgnored()
{
	writeln("SIGPIPE ignored (does not kill the supervisor)");
	auto r = signalRun([SIGPIPE, SIGTERM]);
	check("survived SIGPIPE and still forwarded SIGTERM", emitted(r.lines, `"signal":15`));
	check("exit is the agent's code (42)", r.code == 42);
}

private void agentCrash()
{
	writeln("agent crash (SIGKILL)");
	auto r = run(["MOCK_MODE": "crash"]);
	check("start event captured before the crash", emitted(r.lines, `"started":1`));
	check("crash surfaced as a non-zero exit", r.code != 0);
	check("crash raised a failed lifecycle event", emitted(r.lines, `"status":"failed"`));
}

private void deadSinkLogs()
{
	writeln("dead sink: failure logged, run unaffected");
	auto r = run(["MOCK_LINES": "1", "AGENT_NOTIFY_URL": "http://127.0.0.1:1/notify"]);
	check("output still streamed", emitted(r.lines, `"i":0`));
	check("dead sink does not fail the run (exit 0)", r.code == 0);
	check("sink failure logged to stderr", r.err.canFind("sink failed"));
}

/// A dead sink costs each line its retries; stdout, the run's source of truth, must still
/// get every line of a burst before the supervisor exits (#104).
private void deadSinkBurst()
{
	writeln("dead sink: a burst still reaches stdout in full");
	// The flush limit is cut short: 42 events at three refused attempts each would
	// otherwise hold the exit for most of the default minute.
	auto r = run(["MOCK_LINES": "40", "AGENT_NOTIFY_URL": "http://127.0.0.1:1/notify",
			"AGENT_SINK_FLUSH_MS": "2000"]);
	check("all 40 lines streamed", payloadCount(r.lines) == 40);
	check("exit 0", r.code == 0);
}

/// A consumer that settles its work on the terminal event never hears that the agent
/// finished when the supervisor exits with that event still queued. Each POST here takes
/// long enough that the queue is over eight seconds behind when the agent exits; the
/// supervisor must wait for the sink rather than leave after five.
private void slowSinkGetsTerminalEvent()
{
	writeln("slow sink: the terminal event is still delivered");
	ushort port;
	auto listener = listenLocal(port);

	auto pipes = pipeProcess([supervisor, "--", mock], Redirect.stdout,
		withSource(["MOCK_LINES": "5", "AGENT_NOTIFY_URL": "http://127.0.0.1:" ~ port.to!string ~ "/notify"]));

	// 7 posts: `agent started`, the 5 agent outputs, then `agent succeeded`.
	string[] posts;
	foreach (_; 0 .. 7)
	{
		auto conn = acceptWithin(listener, 5.seconds);
		if (conn is null)
			break;
		posts ~= readBody(conn);
		Thread.sleep(1200.msecs);
		conn.send("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
		conn.close();
	}
	foreach (line; pipes.stdout.byLine)
	{
	}
	const code = wait(pipes.pid);
	listener.close();

	check("every event delivered", posts.length == 7);
	check("terminal event delivered", emitted(posts, `"status":"succeeded"`) && emitted(posts, `"exitCode":0`));
	check("exit 0", code == 0);
}

/// A sink that accepts and never answers must not hold the pod: the supervisor leaves
/// when `AGENT_SINK_FLUSH_MS` has passed, and says what it left behind.
private void hungSinkReleasesAtFlushLimit()
{
	writeln("hung sink: the supervisor exits at AGENT_SINK_FLUSH_MS");
	ushort port;
	auto listener = listenLocal(port); // never accepted: a POST connects, then waits

	const started = MonoTime.currTime;
	auto r = run(["MOCK_LINES": "1", "AGENT_NOTIFY_URL": "http://127.0.0.1:" ~ port.to!string ~ "/notify",
			"AGENT_SINK_FLUSH_MS": "300"]);
	const took = MonoTime.currTime - started;
	listener.close();

	check("output still streamed", emitted(r.lines, `"i":0`));
	check("exit 0", r.code == 0);
	check("released at the configured limit, not the default", took < 3.seconds);
	check("undelivered events reported", r.err.canFind("sinks still behind at exit"));
}

private void orphanRobustness()
{
	writeln("orphan robustness (must not hang)");
	auto r = run(["MOCK_MODE": "orphan", "MOCK_LINES": "2", "MOCK_EXIT": "0"]);
	check("both events streamed", payloadCount(r.lines) == 2);
	check("exit 0 without hanging", r.code == 0);
}

/// A real agent CLI can emit its terminal result and then never exit. The
/// supervisor must treat the terminal event as the end of the run and force the
/// lingering process down instead of blocking until the Job deadline (issue #58).
private void terminalShutdown()
{
	// The agent ignores SIGTERM (like a real CLI wedged on a lingering worker), so
	// the supervisor must escalate to SIGKILL — and still report the agent's own
	// success, not the signal that killed it.
	writeln("terminal event force-kills a wedged agent (SIGKILL escalation)");
	auto k = run(["MOCK_MODE": "linger", "MOCK_IGNORE_TERM": "1", "MOCK_LINES": "2",
			"AGENT_EXIT_GRACE_MS": "200"]);
	check("agent outputs streamed before the terminal event", payloadCount(k.lines) == 2);
	check("terminal result forwarded", emitted(k.lines, `"is_error":false`));
	check("exit 0 after SIGKILL (not a deadline)", k.code == 0);
	check("agent succeeded lifecycle event raised",
		emitted(k.lines, `"status":"succeeded"`) && emitted(k.lines, `"exitCode":0`));

	// The agent dies on SIGTERM: the supervisor must report the agent's result
	// (exit 0), not the SIGTERM termination code.
	writeln("terminal event shuts a lingering agent down (SIGTERM, success preserved)");
	auto t = run(["MOCK_MODE": "linger", "MOCK_LINES": "1", "AGENT_EXIT_GRACE_MS": "200"]);
	check("exit 0 from the agent's successful result, not the kill signal", t.code == 0);
	check("agent succeeded lifecycle event raised", emitted(t.lines, `"status":"succeeded"`));
}

/// An agent that neither exits nor emits a terminal event left the supervisor waiting
/// until the kubelet killed the pod at the Job deadline — which took the terminal event
/// with it, so downstream saw a run that simply stopped (issue #48).
private void runDeadline()
{
	writeln("run deadline forces a wedged agent down and still reports");
	auto r = run(["MOCK_MODE": "wedge", "MOCK_LINES": "1", "AGENT_DEADLINE_MS": "700",
			"AGENT_EXIT_GRACE_MS": "200"]);
	check("output before the wedge still streamed", payloadCount(r.lines) == 1);
	check("exit is the deadline code (124)", r.code == 124);
	check("terminal lifecycle event still raised",
		emitted(r.lines, `"status":"failed"`) && emitted(r.lines, `"exitCode":124`));
	check("deadline logged to stderr", r.err.canFind("run deadline expired"));
}

/// The agent's stderr carries its auth failures, rate limits and stack traces. Inherited,
/// it landed raw in the pod log the controller caps into status.output, where a consumer
/// parsing events could not tell a crash trace from a malformed event (issue #47).
private void stderrForwarding()
{
	writeln("agent stderr forwarded to the pod log, tagged");
	auto r = run(["MOCK_LINES": "1", "MOCK_STDERR": "auth failed: invalid api key"]);
	check("run unaffected (exit 0)", r.code == 0);
	check("agent stderr tagged in the supervisor's stderr",
		r.err.canFind("[agent] auth failed: invalid api key"));
	check("agent stderr stays off the event stream",
		!r.lines.any!(line => line.canFind("auth failed")));

	// Far past a 64 KiB pipe buffer. The supervisor blocks on the write once stderr
	// fills, so a consumer draining stdout to EOF before touching stderr never sees
	// either stream finish — the run hangs until something kills the pod (#127).
	writeln("a chatty agent's stderr does not deadlock the run");
	auto loud = run(["MOCK_LINES": "1", "MOCK_STDERR": "warn: retrying upstream call",
			"MOCK_STDERR_LINES": "4000"]);
	check("run completes (exit 0)", loud.code == 0);
	check("every stderr line forwarded",
		loud.err.splitLines.count!(line => line.canFind("[agent] warn: retrying")) == 4000);
}

private void badArgv()
{
	writeln("missing agent binary");
	auto r = drain(pipeProcess([supervisor, "--", "/no-such-agent-binary-xyz"],
			Redirect.stdout | Redirect.stderr, withSource(null)));
	check("exit 1", r.code == 1);
	check("not-found logged to stderr", r.err.canFind("agent not found"));
	check("not-found raised as a lifecycle event", emitted(r.lines, `"reason":"not-found"`));
}

private void unsupportedProvider()
{
	writeln("unsupported provider refused before the agent starts");
	auto r = run(["MOCK_LINES": "3", "AGENT_MODEL": "claude-sonnet-4-6", "AGENT_PROVIDER": "bedrock"]);
	check("exit 1", r.code == 1);
	check("provider refusal raised as a lifecycle event", emitted(r.lines, `"reason":"provider"`));
	check("agent never ran", payloadCount(r.lines) == 0);
}

/// output.watch: an agent whose deliverable is a FILE gets it raised as a named
/// event on the normal stream, before the terminal exit event a consumer stops on.
private void watchedFiles()
{
	writeln("watched files raised as events");
	const root = buildPath(tempDir, "itest-watch");
	const artifact = buildPath(root, "target", "result.json");
	if (artifact.exists)
		remove(artifact);

	auto r = run([
		"MOCK_LINES": "1",
		"MOCK_WRITE_FILE": artifact,
		"MOCK_WRITE_BODY": `{"gap":"found"}`,
		"WORKSPACE_DIR": root,
		"AGENT_WATCH": `[{"event":"planning.result","path":"target/result.json"}]`,
	]);

	check("run completes (exit 0)", r.code == 0);
	check("file event raised with its name", emitted(r.lines, `"event":"planning.result"`));
	check("file event carries the contents", emitted(r.lines, `{\"gap\":\"found\"}`));
	check("file event tagged with its kind", emitted(r.lines, `"kind":"file"`));

	// Ordering is the contract: a consumer that stops at the terminal event must not
	// have to look past it for the artifact.
	size_t fileAt = size_t.max, exitAt = size_t.max;
	foreach (i, line; r.lines)
	{
		if (fileAt == size_t.max && line.canFind(`"kind":"file"`))
			fileAt = i;
		if (exitAt == size_t.max && line.canFind(`"status":"succeeded"`))
			exitAt = i;
	}
	check("file event precedes the terminal event", fileAt < exitAt);

	if (artifact.exists)
		remove(artifact);
}

/// A declared artifact the agent never produced still reports, so a consumer learns
/// the run delivered nothing instead of waiting on an event that never comes.
private void watchedFileMissing()
{
	writeln("missing watched file reports a reason");
	const root = buildPath(tempDir, "itest-watch-missing");
	auto r = run([
		"MOCK_LINES": "1",
		"WORKSPACE_DIR": root,
		"AGENT_WATCH": `[{"event":"planning.result","path":"target/never.json"}]`,
	]);

	check("run completes (exit 0)", r.code == 0);
	check("missing artifact still raises its event",
		emitted(r.lines, `"event":"planning.result"`));
	check("missing artifact says why", emitted(r.lines, `"reason":"missing"`));
	check("missing artifact carries no content", !emitted(r.lines, `"content"`));
}

/// Run the mock with an uploading watch against an HTTP fixture on `port` answering
/// one request per entry of `statuses`, in order; the last request it received (empty
/// when none came) and the run.
private Result uploadRun(string[] statuses, string artifactBody,
	string[string] extra, out Request received)
{
	const root = buildPath(tempDir, "itest-upload");
	const artifact = buildPath(root, "out", "report.md");
	if (artifact.exists)
		remove(artifact);

	ushort port;
	auto listener = listenLocal(port);

	string[string] env = [
		"MOCK_LINES": "1",
		"MOCK_WRITE_FILE": artifact,
		"MOCK_WRITE_BODY": artifactBody,
		"WORKSPACE_DIR": root,
		"UPLOAD_HEADERS": "Authorization: Bearer upload-t0ken",
		"AGENT_WATCH": `[{"event":"report.ready","path":"out/report.md","upload":`
			~ `{"url":"http://127.0.0.1:` ~ port.to!string ~ `/files/{agent}/{event}",`
			~ `"headers_secret":"UPLOAD_HEADERS"}}]`,
	];
	foreach (k, v; extra)
		env[k] = v;
	auto pipes = pipeProcess([supervisor, "--", mock], Redirect.stdout | Redirect.stderr,
		withSource(env));

	// Only an upload that is actually attempted reaches the fixture; an over-cap file
	// never does, so the wait must not outlast a short window.
	auto readable = new SocketSet(1);
	foreach (status; statuses.length ? statuses : [""])
	{
		readable.reset();
		readable.add(listener);
		if (Socket.select(readable, null, null, status.length ? postDeadline : 3.seconds) <= 0)
			break;
		auto conn = listener.accept();
		received = readRequest(conn);
		conn.send("HTTP/1.1 " ~ status ~ "\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
		conn.close();
	}
	auto r = drain(pipes);
	listener.close();
	if (artifact.exists)
		remove(artifact);
	return r;
}

/// output.watch with `upload`: the file's bytes go to the run-expanded url with the
/// header its secret names, and the event reports the size and digest, not the content.
private void uploadedFile()
{
	writeln("watched file uploaded by reference");
	Request req;
	auto r = uploadRun(["201 Created"], "report body", null, req);

	check("run completes (exit 0)", r.code == 0);
	check("upload POSTed to the expanded url",
		req.head.startsWith("POST /files/test-agent/report.ready "));
	check("upload carries the file's bytes", req.body_ == "report body");
	check("upload is an octet-stream", req.head.toLower.canFind("content-type: application/octet-stream"));
	check("upload sends the header block", req.head.canFind("Bearer upload-t0ken"));
	check("event says uploaded", emitted(r.lines, `"uploaded":true`));
	check("event carries the byte count", emitted(r.lines, `"bytes":11`));
	check("event carries the sha256",
		emitted(r.lines, `"sha256":"` ~ sha256Hex("report body") ~ `"`));
	check("event carries no content", !emitted(r.lines, `"content"`));
	check("credential never reaches the stream", !emitted(r.lines, "upload-t0ken"));
}

/// A refused upload still raises the event, saying why, and logs only the status. A
/// refusal is final: the same bytes would get the same answer, so it is sent once.
private void uploadRejected()
{
	writeln("rejected upload reports a reason");
	Request req;
	auto r = uploadRun(["400 Bad Request", "201 Created"], "report body", null, req);

	check("run completes (exit 0)", r.code == 0);
	check("rejected upload says why", emitted(r.lines, `"reason":"upload-failed"`));
	check("rejected upload claims no upload", !emitted(r.lines, `"uploaded"`));
	check("rejection logged with its status", r.err.canFind("upload rejected: 400"));
}

/// A receiver that is briefly unavailable (a rollout) gets the upload again once it is
/// back, and the event says uploaded.
private void uploadRetried()
{
	writeln("upload retried past a transient failure");
	Request req;
	auto r = uploadRun(["503 Service Unavailable", "201 Created"], "report body", null, req);

	check("run completes (exit 0)", r.code == 0);
	check("retried upload carries the file's bytes", req.body_ == "report body");
	check("retried upload says uploaded", emitted(r.lines, `"uploaded":true`));
	check("transient failure logged with its status", r.err.canFind("upload rejected: 503"));
}

/// A file past MAX_UPLOAD_BYTES is never sent and reports `too-large`.
private void uploadTooLarge()
{
	writeln("over-cap upload reports too-large");
	Request req;
	auto r = uploadRun([], "report body", ["MAX_UPLOAD_BYTES": "4"], req);

	check("run completes (exit 0)", r.code == 0);
	check("over-cap file says too-large", emitted(r.lines, `"reason":"too-large"`));
	check("over-cap file never uploaded", req.head.length == 0);
}

private string sha256Hex(string data)
{
	import std.digest : LetterCase, toHexString;
	import std.digest.sha : sha256Of;

	return toHexString!(LetterCase.lower)(sha256Of(data)).idup;
}

/// The harness's session id is raised as a `kind:"session"` event when its stream
/// announces it, and once more right before the terminal event, because the controller
/// reads status.sessionId from the capped tail of the pod log.
private void sessionAnnounced()
{
	writeln("session id announced");
	auto r = run(["MOCK_SESSION": "sess-42", "MOCK_LINES": "1", "AGENT_MODEL": "claude-sonnet-4-6"]);
	const sessionEvents = r.lines.count!(l => l.canFind(`"kind":"session","id":"sess-42"`));
	const lastSession = r.lines.length >= 2 ? r.lines[$ - 2] : "";

	check("run completes (exit 0)", r.code == 0);
	check("session event raised on announce and before exit", sessionEvents == 2);
	check("last session event precedes the terminal event",
		lastSession.canFind(`"kind":"session"`) && r.lines[$ - 1].canFind(`"status":"succeeded"`));
}

/// The run's conversation state is archived and POSTed so a later run can continue
/// it. Exercises the real supervisor against a real HTTP endpoint: a unit test cannot
/// catch a save that never leaves the process, which is exactly the class of failure
/// this subsystem keeps producing.
private void conversationSaved()
{
	writeln("conversation state saved");
	const home = buildPath(tempDir, "itest-conv-home");
	const stateDir = buildPath(home, ".claude", "projects", "-workspace-target");
	mkdirRecurse(stateDir);
	write(buildPath(stateDir, "conv-new.jsonl"), `{"turn":"one"}`);

	ushort port;
	auto listener = listenLocal(port);

	auto pipes = pipeProcess([supervisor, "--", mock], Redirect.stdout,
		withSource([
			"MOCK_LINES": "1",
			"HOME": home,
			"AGENT_MODEL": "claude-sonnet-4-6",
			"AGENT_CONVERSATION_SOURCE": "http://127.0.0.1:" ~ port.to!string ~ "/conversations",
			"AGENT_CONVERSATION_PIN": "conv-new",
		]));

	string body_;
	auto conn = acceptWithin(listener);
	if (conn !is null)
	{
		body_ = readBody(conn);
		conn.send("HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
		conn.close();
	}
	foreach (line; pipes.stdout.byLine)
	{
	}
	const code = wait(pipes.pid);
	listener.close();

	check("run completes (exit 0)", code == 0);
	check("state archive posted", body_.length > 0);
	// gzip magic: the transcript travels as a binary archive, never as text on the
	// event stream (which caps far below a real conversation).
	check("posted body is a gzip archive",
		body_.length > 2 && body_[0] == '\x1f' && body_[1] == '\x8b');
	archiveReadableBySystemTar(body_);

	try
		rmdirRecurse(home);
	catch (Exception)
	{
	}
}

/// The supervisor writes the archive itself (it is exec'd by the Station's own base
/// image, and amazonlinux:2023 ships no tar), so the format has to be checked against
/// something other than the writer: a real GNU tar must EXTRACT it, to the same path
/// with the same bytes, or a restore gets nothing back. Skipped on a distro without
/// tar — which is the very case the in-process writer exists for, and where the
/// supervisor's own round-trip unittests carry the proof instead.
private void archiveReadableBySystemTar(string archive)
{
	if (executeShell("command -v tar").status != 0)
	{
		writeln("  SKIP  system tar cross-check (no tar on this distro)");
		return;
	}

	const archivePath = buildPath(tempDir, "itest-conv.tgz");
	const extractDir = buildPath(tempDir, "itest-conv-extract");
	write(archivePath, archive);
	mkdirRecurse(extractDir);

	const extracted = execute(["tar", "-xzf", archivePath, "-C", extractDir]);
	check("system tar extracts the archive", extracted.status == 0);

	const transcript = buildPath(extractDir, ".claude", "projects", "-workspace-target",
		"conv-new.jsonl");
	check("extracted transcript matches the original",
		exists(transcript) && readText(transcript) == `{"turn":"one"}`);

	remove(archivePath);
	rmdirRecurse(extractDir);
}

/// A run with nothing to save posts nothing at all — a fresh conversation must not
/// cost a request, and an unconfigured registry must not be contacted.
private void conversationNotSaved()
{
	writeln("no conversation, no save");
	auto r = run(["MOCK_LINES": "1"]);
    check("run completes (exit 0)", r.code == 0);
	check("no save attempted", !r.err.canFind("[conversation]"));
}

/// A run asked to continue conversation `prev-1` and save as `new-2`, with the argv a
/// Claude run gets, against a mock that resumes only a transcript it finds under
/// `home`. `extra` is added to the mock's environment.
private Result resumingRun(string home, string[string] extra = null)
{
	string[string] env = [
		"HOME": home,
		"AGENT_MODEL": "claude-sonnet-4-6",
		"AGENT_CONVERSATION_ID": "prev-1",
		"MOCK_RESUME_STATE": "1",
		"MOCK_SESSION": "new-2",
		"MOCK_ARGV": "1",
		"MOCK_LINES": "1",
	];
	foreach (name, value; extra)
		env[name] = value;
	return drain(pipeProcess([
			supervisor, "--", mock, "--print", "--resume", "prev-1", "--fork-session",
			"--session-id", "new-2", "--", "the task"
		], Redirect.stdout | Redirect.stderr, withSource(env)));
}

/// A fresh home directory for a resuming run, holding `content` at `relativePath`.
private string resumeHome(string name, string relativePath, string content)
{
	const home = buildPath(tempDir, name);
	if (home.exists)
		rmdirRecurse(home);
	const file = buildPath(home, relativePath);
	mkdirRecurse(file.dirName);
	write(file, content);
	return home;
}

/// What a run that fell back to a fresh conversation must show: the agent ran once,
/// without the resume, under the id it saves as, and one lifecycle line says why.
private void checkStartedFresh(Result r)
{
	const argv = r.lines.filter!(l => l.canFind(`"argv":`)).array;

	check("run completes (exit 0)", r.code == 0);
	check("the agent ran once, fresh", argv.length == 1 && !argv[0].canFind("--resume")
			&& !argv[0].canFind("--fork-session"));
	check("the fresh run keeps its own session id and its prompt",
		argv.length == 1 && argv[0].canFind(`"--session-id","new-2","--","the task"`));
	check("the agent's output is streamed", payloadCount(r.lines) == 1);
	check("one lifecycle line says the conversation was not resumed", r.lines.count!(
			l => l.canFind(`"kind":"lifecycle"`) && l.canFind(`"phase":"agent"`)
			&& l.canFind(`"status":"running"`) && l.canFind(`"tool":"conversation"`)
			&& l.canFind(`"reason":"resume-failed"`)) == 1);
	check("the refused attempt's result is not streamed", !emitted(r.lines, "error_during_execution"));
	check("the agent phase starts once and ends succeeded",
		r.lines.count!(l => l.canFind(`"status":"started"`)) == 1
			&& r.lines[$ - 1].canFind(`"status":"succeeded"`));
	check("the log names the conversation and the fresh start",
		r.err.canFind("[conversation] prev-1 could not be continued")
			&& r.err.canFind("starting a fresh conversation"));
}

/// The restored state was written by another vendor's CLI, so this CLI finds no
/// session to resume. The run starts a fresh conversation instead of failing.
private void conversationOfAnotherVendorStartsFresh()
{
	writeln("a conversation another vendor wrote starts fresh");
	const home = resumeHome("itest-resume-other-vendor",
		buildPath(".gemini", "tmp", "workspace", "chats", "session-1.json"), `{"messages":[]}`);
	checkStartedFresh(resumingRun(home));
	rmdirRecurse(home);
}

/// The restored state holds the session, so the run continues it as before.
private void conversationOfSameVendorResumes()
{
	writeln("a conversation the same vendor wrote is resumed");
	const home = resumeHome("itest-resume-same-vendor",
		buildPath(".claude", "projects", "-workspace-target", "prev-1.jsonl"), `{"turn":"one"}`);
	auto r = resumingRun(home);
	const argv = r.lines.filter!(l => l.canFind(`"argv":`)).array;

	check("run completes (exit 0)", r.code == 0);
	check("the agent ran once, resuming", argv.length == 1
			&& argv[0].canFind(`"--resume","prev-1","--fork-session","--session-id","new-2"`));
	check("no fresh start is reported", !emitted(r.lines, "resume-failed")
			&& !r.err.canFind("[conversation]"));
	check("the session is announced before the agent's output",
		countUntilContaining(r.lines, `"kind":"session","id":"new-2"`)
			< countUntilContaining(r.lines, `"i":0`));
	check("the agent's output is streamed", payloadCount(r.lines) == 1);
	rmdirRecurse(home);
}

/// The restored transcript is there but not one the CLI can read. Same outcome as a
/// missing one: a fresh conversation and a line saying so.
private void unusableConversationStartsFresh()
{
	writeln("an unusable stored conversation starts fresh");
	const home = resumeHome("itest-resume-unusable",
		buildPath(".claude", "projects", "-workspace-target", "prev-1.jsonl"), "not a transcript");
	checkStartedFresh(resumingRun(home));
	rmdirRecurse(home);
}

/// An agent that resumed its conversation and then failed is not run again: only a
/// CLI that never started a session is given the fresh start.
private void resumedAgentFailureIsNotRetried()
{
	writeln("a resumed agent that fails is not run again");
	const home = resumeHome("itest-resume-fails-later",
		buildPath(".claude", "projects", "-workspace-target", "prev-1.jsonl"), `{"turn":"one"}`);
	auto r = resumingRun(home, ["MOCK_EXIT": "3"]);

	check("exit 3", r.code == 3);
	check("the agent ran once", r.lines.count!(l => l.canFind(`"argv":`)) == 1);
	check("no fresh start is reported", !emitted(r.lines, "resume-failed"));
	rmdirRecurse(home);
}

/// One HTTP request as the fixture received it.
private struct Request
{
	string head; /// request line + headers
	string body_;
}

/// Read one HTTP request from `conn` and return its body (Content-Length bytes).
private string readBody(Socket conn)
{
	return readRequest(conn).body_;
}

/// Read one HTTP request from `conn`: its head, and its Content-Length body.
private Request readRequest(Socket conn)
{
	char[4096] buf;
	string data;
	while (true)
	{
		const n = conn.receive(buf[]);
		if (n <= 0)
			break;
		data ~= buf[0 .. cast(size_t) n].idup;
		const headerEnd = data.indexOf("\r\n\r\n");
		if (headerEnd != -1)
		{
			const length = contentLength(data[0 .. headerEnd]);
			const bodyStart = headerEnd + 4;
			if (data.length - bodyStart >= length)
				return Request(data[0 .. headerEnd], data[bodyStart .. bodyStart + length]);
		}
	}
	return Request.init;
}

private size_t contentLength(string headers)
{
	foreach (line; headers.splitLines)
		if (line.toLower.startsWith("content-length:"))
			return line[15 .. $].strip.to!size_t;
	return 0;
}

private enum realtimeToken = "t-rt";

/// Start a realtime supervisor on `port` over the mock, with `extra` on top of a stdin
/// session that idles out after a minute.
private ProcessPipes realtimeRun(ushort port, string[string] extra)
{
	string[string] env = [
		"AGENT_MODEL": "claude-sonnet-4-6",
		"AGENT_REALTIME_STYLE": "stdin",
		"AGENT_REALTIME_TOKEN": realtimeToken,
		"AGENT_REALTIME_PORT": port.to!string,
		"AGENT_REALTIME_IDLE_MS": "60000",
		"MOCK_MODE": "chat",
		"MOCK_SESSION": "sess-rt",
	];
	foreach (k, v; extra)
		env[k] = v;
	return pipeProcess([supervisor, "--", mock], Redirect.stdout | Redirect.stderr, withSource(env));
}

/// POST `body_` to `path` on the realtime supervisor at `port`, retrying until it
/// listens: the response status, or 0 when nothing answered within ten seconds.
private int postRealtime(ushort port, string path, string token, string body_ = "")
{
	foreach (attempt; 0 .. 100)
	{
		try
		{
			auto sock = new TcpSocket(new InternetAddress("127.0.0.1", port));
			scope (exit)
				sock.close();
			sock.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, 10.seconds);
			const auth = token.length ? "Authorization: Bearer " ~ token ~ "\r\n" : "";
			sock.send("POST " ~ path ~ " HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\n"
				~ auth ~ "Content-Length: " ~ body_.length.to!string ~ "\r\nConnection: close\r\n\r\n" ~ body_);
			char[512] buf;
			const n = sock.receive(buf[]);
			return n >= 12 ? buf[9 .. 12].to!int : 0;
		}
		catch (SocketException)
			Thread.sleep(100.msecs);
	}
	return 0;
}

/// A stdin session runs its first prompt and every posted one in order on one process,
/// announces its session, idles out with exit 0, and never hands the agent its token.
private void realtimeStdinTurns()
{
	writeln("realtime stdin session runs posted turns and idles out");
	const port = freePort();
	auto pipes = realtimeRun(port, ["AGENT_REALTIME_PROMPT": "one", "AGENT_REALTIME_IDLE_MS": "1500"]);
	const accepted = postRealtime(port, "/v1/prompt", realtimeToken, `{"prompt":"two"}`);
	auto r = drain(pipes);

	check("posted prompt accepted (202)", accepted == 202);
	check("both turns answered in order", emitted(r.lines, `"result":"echo:one"`)
		&& emitted(r.lines, `"result":"echo:two"`)
		&& r.lines.countUntilContaining(`echo:one`) < r.lines.countUntilContaining(`echo:two`));
	check("second turn completed ok", emitted(r.lines, `"kind":"turn","turn":2,"status":"completed","ok":true`));
	check("session announced", emitted(r.lines, `"kind":"session","id":"sess-rt"`));
	check("agent never sees the token", emitted(r.lines, `"token":""`));
	check("idle end exits 0", r.code == 0);
}

/// Requests without the run's token or a prompt are refused, and a close ends the
/// session once its queued turn ran, long before the idle window.
private void realtimeAuthAndClose()
{
	writeln("realtime session refuses bad requests and ends on close");
	const began = MonoTime.currTime;
	const port = freePort();
	auto pipes = realtimeRun(port, null);
	const unauthorized = postRealtime(port, "/v1/prompt", "", `{"prompt":"x"}`);
	const empty = postRealtime(port, "/v1/prompt", realtimeToken, `{"prompt":""}`);
	const accepted = postRealtime(port, "/v1/prompt", realtimeToken, `{"prompt":"three"}`);
	const closed = postRealtime(port, "/v1/close", realtimeToken);
	auto r = drain(pipes);

	check("no token refused (401)", unauthorized == 401);
	check("empty prompt refused (400)", empty == 400);
	check("prompt and close accepted (202)", accepted == 202 && closed == 202);
	check("queued turn ran before the close", emitted(r.lines, `"result":"echo:three"`));
	check("close ends the session with exit 0, before the idle window",
		r.code == 0 && MonoTime.currTime - began < 30.seconds);
}

/// A per-turn vendor spawns a process per prompt, resuming the session the first turn
/// announced on every later one.
private void realtimePerTurn()
{
	writeln("realtime per-turn session resumes the announced thread");
	const port = freePort();
	auto pipes = realtimeRun(port, [
		"AGENT_MODEL": "gpt-5-codex",
		"AGENT_REALTIME_STYLE": "turn",
		"AGENT_REALTIME_PROMPT": "one",
		"AGENT_REALTIME_NEXT_ARGV": `["` ~ mock ~ `","resume","@@AGENT_SESSION@@","@@AGENT_PROMPT@@"]`,
		"MOCK_MODE": "turn",
		"MOCK_SESSION": "thr-1",
	]);
	const accepted = postRealtime(port, "/v1/prompt", realtimeToken, `{"prompt":"two"}`);
	const closed = postRealtime(port, "/v1/close", realtimeToken);
	auto r = drain(pipes);

	check("prompt and close accepted (202)", accepted == 202 && closed == 202);
	check("first turn ran the first argv", emitted(r.lines, `"argv":[]`));
	check("second turn resumed the announced thread", emitted(r.lines, `"argv":["resume","thr-1","two"]`));
	check("per-turn session exits 0", r.code == 0);
}

/// A resumed session sends no prompt of its own: it announces the session it continues
/// and waits, running no turn, until it idles out.
private void realtimeResumeWaits()
{
	writeln("resumed realtime session waits for prompts");
	const port = freePort();
	auto pipes = realtimeRun(port, [
		"AGENT_CONVERSATION_PIN": "sess-old",
		"MOCK_SESSION": "sess-old",
		"AGENT_REALTIME_IDLE_MS": "800",
	]);
	auto r = drain(pipes);

	check("resumed session announced", emitted(r.lines, `"kind":"session","id":"sess-old"`));
	check("no turn ran", !emitted(r.lines, `"kind":"turn"`));
	check("idle end exits 0", r.code == 0);
}

/// SIGTERM ends an idle session gracefully: exit 0 and a terminal event.
private void realtimeSigterm()
{
	writeln("realtime session ends gracefully on SIGTERM");
	const port = freePort();
	auto pipes = realtimeRun(port, null);
	const ready = postRealtime(port, "/v1/prompt", "wrong", `{"prompt":"x"}`);
	kill(pipes.pid.processID, SIGTERM);
	auto r = drain(pipes);

	check("session was serving (401 for a wrong token)", ready == 401);
	check("SIGTERM ends with exit 0", r.code == 0);
	check("terminal event raised", r.lines.length > 0 && r.lines[$ - 1].canFind(`"status":"succeeded"`));
}

/// A session still open at the run deadline is ended with the timeout code.
private void realtimeDeadline()
{
	writeln("realtime session ends at the run deadline");
	const port = freePort();
	auto r = drain(realtimeRun(port, ["AGENT_DEADLINE_MS": "1000"]));

	check("deadline exits 124", r.code == 124);
}

/// A vendor that keeps no conversation state says so once: every turn starts fresh.
private void realtimeNoContinuity()
{
	writeln("realtime session warns when turns cannot continue");
	const port = freePort();
	auto r = drain(realtimeRun(port, [
		"AGENT_MODEL": "exec",
		"AGENT_REALTIME_STYLE": "turn",
		"AGENT_REALTIME_PROMPT": "one",
		"AGENT_REALTIME_IDLE_MS": "800",
		"MOCK_MODE": "turn",
	]));

	check("no-continuity warning raised", emitted(r.lines, `"reason":"no-continuity"`));
	check("turn ran and the session exits 0", emitted(r.lines, `"kind":"turn","turn":1,"status":"completed"`)
		&& r.code == 0);
}

/// Index of the first line containing `needle`, or the line count when none does.
private size_t countUntilContaining(string[] lines, string needle)
{
	foreach (i, line; lines)
		if (line.canFind(needle))
			return i;
	return lines.length;
}
