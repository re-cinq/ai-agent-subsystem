module supervise;

import core.stdc.signal : signal, SIG_IGN, SIGINT, SIGTERM;
import core.sys.posix.signal : kill, SIGKILL, SIGPIPE;
import core.sys.posix.unistd : _exit;
import core.sys.posix.sys.types : pid_t;
import core.time : Duration, MonoTime, msecs, seconds;

import vibe.core.core : disableDefaultSignalHandlers, runTask, sleep;
import vibe.core.process : pipeProcess, Redirect, ProcessPipes;
import vibe.stream.operations : readLine;

import std.conv : to;
import std.process : environment;

import agentcore.vendors.select : agentForModel, validatedProviderEnv;
import std.file : exists;
public import agentcore.core.env : deadlineExitCode;
import agentcore.core.env : defaultExitGraceMs, defaultMaxUploadBytes, defaultSinkFlushMs, defaultWorkspace,
	envAgentName, envConversationId, envConversationPin, envConversationSource, envDeadlineMs, envExitGraceMs,
	envDelivery, envMaxUploadBytes, envModel, envProvider, envSelect, envSinkFlushMs, envWatch, envWorkspace;
import agentcore.delivery.plan : DeliveryPlan, delivers, parsePlan;
import agentcore.crds.output_sink : OutputSink;
import agentcore.output.event : EventSource, sourceFromEnv;
import agentcore.core.exec : findExecutable;
import agentcore.output.fileevent : parseWatches, readWatched, toJson, uploadWatched;
import agentcore.output.lifecycle : LifecycleEvent, Phase, Status, toJson;
import agentcore.core.log : logError;
import agentcore.output.output : sinksFromEnv;
import agentcore.output.selectmatcher : parseSelectors, selected;
import agentcore.output.session : sessionEvent, sessionIdFor;
import agentcore.output.terminal : terminalFor;
import archive : collect, tarGz;
import outbox : fillOutbox, headOf;
import resume : ResumeGate, resumeFailed;
import sink : emit, flushSinks, postConversation, postUpload;

/// How often the wait loop polls the agent's exit / terminal-event state.
enum pollInterval = 20.msecs;

/// Defensive ceiling on a single stdout event line, so a malformed agent stream with no
/// newline can't buffer without bound. Well above any real stream-json event; a line past
/// it throws, the reader task stops (the run still ends via process exit), rather than
/// growing memory until the pod is OOM-killed.
private enum maxEventLineBytes = 16 * 1024 * 1024;

/// Cap on how long the final stdout drain waits for the reader to reach EOF before the
/// hard exit — long enough to flush a large final burst, short enough that a grandchild
/// holding the pipe open can't stall pod teardown.
enum drainDeadline = 2000.msecs;

/// Prefix on every forwarded agent stderr line, so the pod log distinguishes the agent's
/// diagnostics from the supervisor's own and from the JSONL events on stdout.
private enum agentStderrTag = "[agent] ";

/// PID of the spawned agent, shared with the signal handler; 0 before the spawn and
/// once the agent is reaped, when the number may already belong to another process.
private __gshared pid_t g_childPid = 0;

/// A termination signal that arrived before the agent had a pid, delivered to it once
/// it does instead of being lost (#128).
private __gshared int g_pendingSignal = 0;

/// Set once a termination signal reached a batch run: whatever the agent then exits
/// with, the run is ending and no other attempt may start.
private __gshared bool g_signalled = false;

/// Set in realtime mode, where a termination signal ends the session gracefully — its
/// conversation saved — instead of being forwarded to an agent that may be between turns.
__gshared bool g_realtime = false;

/// Set when a termination signal arrived in realtime mode.
__gshared bool g_terminate = false;

/// Forward a received termination signal to the agent for graceful shutdown, or, in
/// realtime mode, ask the session loop to end.
extern (C) private void forwardSignal(int sig) nothrow @nogc @system
{
	if (g_realtime)
	{
		g_terminate = true;
		return;
	}
	g_signalled = true;
	if (g_childPid > 0)
		kill(g_childPid, sig);
	else
		g_pendingSignal = sig;
}

/// Translate the cluster's `AGENT_PROVIDER` into the variables the vendor's CLI reads, in the
/// supervisor's own environment, which the agent inherits. Here rather than in the controller
/// because only the pod sees the Secret that holds `AGENT_PROVIDER`. Throws for an unsupported provider.
void adoptProviderEnv()
{
	const model = environment.get(envModel, "");
	const provider = environment.get(envProvider, "");
	foreach (name, value; validatedProviderEnv(agentForModel(model), provider))
		environment[name] = value;
}

/// Take over signal handling from vibe: ignore `SIGPIPE` (so a broken sink socket
/// can't kill us) and forward `SIGTERM`/`SIGINT` to the agent once it is running.
/// Call once, before the event loop starts.
void installSignalForwarding()
{
	disableDefaultSignalHandlers();
	signal(SIGPIPE, SIG_IGN);
	signal(SIGTERM, &forwardSignal);
	signal(SIGINT, &forwardSignal);
}

/// Supervise `agentArgv` (built by the controller from the recipe): spawn it,
/// stream its newline-delimited JSON output to stdout and every configured sink,
/// and return its exit code. Runs inside a vibe task so the sinks' HTTP client
/// shares the event loop. (Auth is the agent's own concern — the controller
/// injects provider API keys as env vars.)
int supervise(string[] agentArgv)
{
	const sinks = sinksFromEnv();
	const source = sourceFromEnv();
	const selectors = parseSelectors(environment.get(envSelect, ""));
	const provider = agentForModel(environment.get(envModel, "")).name;
	const grace = exitGraceFromEnv();
	const deadline = deadlineFromEnv();
	const delivery = parsePlan(environment.get(envDelivery, ""));
	const startHead = delivers(delivery) ? headOf(delivery.clone) : "";

	if (findExecutable(agentArgv[0]).length == 0)
	{
		logError("[supervisor] agent not found: " ~ agentArgv[0]);
		emit(sinks, source, agentFailed("not-found").toJson);
		fillOutbox(delivery, 1, startHead);
		return 1;
	}

	try
		adoptProviderEnv();
	catch (Exception e)
	{
		logError("[supervisor] " ~ e.msg);
		emit(sinks, source, agentFailed("provider").toJson);
		fillOutbox(delivery, 1, startHead);
		return 1;
	}

	// The agent is asked to continue a conversation when the controller gave the run
	// one and the vendor's argv carries it. `freshArgv` is the same run without it.
	const resumeId = environment.get(envConversationId, "");
	const freshArgv = resumeId.length ? agentForModel(environment.get(envModel, ""))
		.freshCommand(agentArgv) : agentArgv;
	const begun = MonoTime.currTime;

	string sessionId;
	void delegate(string) nothrow forward = (string payload) nothrow {
		emit(sinks, source, payload, selected(selectors, provider, payload));
		announceSession(sinks, source, provider, payload, sessionId);
	};

	Attempt attempt;
	try
		attempt = new Attempt(agentArgv, freshArgv != agentArgv, provider, forward);
	catch (Exception e)
		return spawnFailed(sinks, source, delivery, startHead, e);

	emit(sinks, source, LifecycleEvent(Phase.agent, Status.started).toJson);

	auto code = attempt.outcome(grace, deadline);

	// The CLI refused the conversation before it started a session: run the agent once
	// more without it. The agent's brief still carries the task; the earlier turns are
	// what the run loses. A run that was told to stop, or is out of time, ends instead.
	const left = deadline - (MonoTime.currTime - begun);
	if (attempt.gate.refused(code) && !g_signalled && (deadline <= Duration.zero || left > Duration.zero))
	{
		foreach (line; attempt.gate.drop())
			logError("[conversation] not resumed, the agent wrote: " ~ line);
		logError("[conversation] " ~ resumeId ~ " could not be continued (the agent exited "
				~ code.to!string ~ " before it started a session); starting a fresh conversation");
		emit(sinks, source, resumeFailed.toJson);

		try
			attempt = new Attempt(freshArgv.dup, false, provider, forward);
		catch (Exception e)
			return spawnFailed(sinks, source, delivery, startHead, e);
		code = attempt.outcome(grace, deadline <= Duration.zero ? deadline : left);
	}
	else
		foreach (line; attempt.gate.release())
			forward(line);

	fillOutbox(delivery, code, startHead);
	finishRun(sinks, source, code, environment.get(envConversationPin, ""), sessionId);
	assert(0, "unreachable");
}

/// The run ends before its agent ran: the process could not be started.
private int spawnFailed(const OutputSink[] sinks, in EventSource source, const DeliveryPlan delivery,
	string startHead, Exception e)
{
	logError("[supervisor] failed to start agent: " ~ e.msg);
	emit(sinks, source, agentFailed("spawn").toJson);
	fillOutbox(delivery, 1, startHead);
	return 1;
}

/// One run of the agent process, its output passing through a `ResumeGate` on its way
/// to `forward`. Spawning throws when the process cannot start.
private final class Attempt
{
	ResumeGate gate;
	AgentProcess agent;

	this(string[] argv, bool resuming, string provider, void delegate(string) nothrow forward)
	{
		gate = ResumeGate(resuming);
		agent = new AgentProcess(argv, false, provider, (string payload) nothrow {
			foreach (line; gate.admit(payload, sessionIdFor(provider, payload).length > 0))
				forward(line);
		});
	}

	/// The exit code to report once the agent is over and its output is read.
	int outcome(Duration grace, Duration deadline)
	{
		const code = awaitOutcome(grace, deadline, agent);
		// Let the reader flush output buffered right up to the terminal event before we
		// hard-exit. Wait for it to drain to EOF rather than a blind fixed sleep (which
		// could cut off a large final burst), but cap the wait: a stray grandchild can hold
		// stdout open forever, and pod teardown must not block on that (#58).
		cast(void) waitFlag(agent.readerDone, drainDeadline);
		return code;
	}
}

/// One spawned agent process: its stdout streamed line by line to `onLine`, its stderr
/// forwarded to the log, and its exit reaped — each in its own task, so the caller's wait
/// loop reacts to whichever comes first. Spawning throws when the process cannot start.
final class AgentProcess
{
	ProcessPipes pipes;
	/// The agent's terminal event, observed on stdout. Some agent CLIs emit this final
	/// event and then fail to exit (a lingering worker keeps the process alive), so the
	/// terminal event — not process exit — is the authoritative "work done" signal.
	bool terminalSeen;
	bool runOk;
	bool readerDone; /// the reader drained stdout to EOF (no output left to flush)
	bool processExited;
	int processCode = 1;

	this(string[] argv, bool withStdin, string provider, void delegate(string) nothrow onLine)
	{
		const redirect = withStdin ? Redirect.stdout | Redirect.stderr | Redirect.stdin
			: Redirect.stdout | Redirect.stderr;
		pipes = pipeProcess(argv, redirect);
		g_childPid = pipes.process.pid;
		if (g_pendingSignal)
			kill(g_childPid, g_pendingSignal);
		g_pendingSignal = 0;

		// Stream stdout in its own task so the agent's *process exit* ends the run,
		// not stdout EOF: a stray child that inherits and holds stdout open would
		// otherwise keep the pipe from ever reaching EOF and hang the loop.
		runTask(() nothrow {
			try
			{
				while (!pipes.stdout.empty)
				{
					auto raw = pipes.stdout.readLine(maxEventLineBytes, "\n");
					if (raw.length == 0)
						continue;
					const payload = cast(string) raw.idup;
					onLine(payload);
					if (terminalSeen)
						continue;
					const terminal = terminalFor(provider, payload);
					if (terminal.reached)
					{
						terminalSeen = true;
						runOk = terminal.ok;
					}
				}
			}
			catch (Exception)
			{
				// stdout closed (normal EOF) or the reader was interrupted on exit.
			}
			readerDone = true;
		});

		// Stream stderr too, tagged. Left inherited it lands raw in the pod log, interleaved
		// with the JSONL event stream the controller caps into status.output — where a
		// consumer parsing events cannot tell a crash trace from a malformed event. It is
		// also the only place an agent CLI prints auth failures, rate limits and stack
		// traces, so a failed run had an exit code and nothing to read (#47).
		runTask(() nothrow {
			try
			{
				while (!pipes.stderr.empty)
				{
					auto raw = pipes.stderr.readLine(maxEventLineBytes, "\n");
					if (raw.length)
						logError(agentStderrTag ~ cast(string) raw.idup);
				}
			}
			catch (Exception)
			{
				// stderr closed (normal EOF) or the reader was interrupted on exit.
			}
		});

		// Reap the agent in its own task so the wait loop can react to the terminal
		// event without blocking on a process that may never exit on its own.
		runTask(() nothrow {
			try
				processCode = pipes.process.wait();
			catch (Exception)
				processCode = 1;
			g_childPid = 0;
			processExited = true;
		});
	}
}

/// Raise a session event when `payload` announces a session id other than `sessionId`,
/// and remember it.
void announceSession(const OutputSink[] sinks, in EventSource source, string provider, string payload,
	ref string sessionId) nothrow
{
	const announced = sessionIdFor(provider, payload);
	if (announced.length == 0 || announced == sessionId)
		return;
	sessionId = announced;
	emit(sinks, source, sessionEvent(sessionId));
}

/// End the run with exit `code`: raise its declared artifacts, save its conversation as
/// `pin`, repeat its session id, raise the terminal event, then hard-exit.
void finishRun(const OutputSink[] sinks, in EventSource source, int code, string pin, string sessionId)
{
	// Raise the recipe's declared artifacts BEFORE the terminal event: a consumer that
	// treats agent/succeeded|failed as end-of-stream must still receive them. The agent
	// has exited and the workspace volume is still mounted, so this is the only point
	// where a file it produced can be read at all (#188).
	emitWatchedFiles(sinks, source, code);
	// Save this run's conversation so a later round can continue it. Before the
	// terminal event for the same reason as the artifacts: a consumer that stops
	// there must not miss it, and the state dir only exists while this pod does.
	saveConversation(pin);
	// Repeat the session id right before the terminal event: the controller keeps only
	// the tail of the pod log, and reads status.sessionId from it.
	if (sessionId.length)
		emit(sinks, source, sessionEvent(sessionId));
	emit(sinks, source, agentExit(code).toJson);

	// Hard-exit instead of joining the reader/waiter and unwinding the event loop.
	// A stray grandchild of the agent (the real Claude CLI spawns workers) can inherit
	// and hold the stdout pipe open, so the reader never reaches EOF and a join would
	// block until the Job's activeDeadlineSeconds — the run pod then never terminates
	// even though the work is done (#58). _exit guarantees PID 1 dies so the pod and
	// Job finish promptly; stdout is already flushed per event, and any grandchildren
	// die with the container once PID 1 is gone.
	flushSinks(finalFlushLimit(code, sinkFlushFromEnv()));
	_exit(code);
	assert(0, "unreachable");
}

/// Read every declared artifact and raise it as a named `kind:"file"` event on the
/// run's normal sinks — inline, or, for a watch with an `upload`, POSTed to its url
/// with the event carrying the size and digest instead. Best-effort by construction: a
/// refused path is skipped, and a missing, oversized or rejected file still raises an
/// event carrying the reason, so a consumer hears "the agent produced nothing" instead
/// of waiting forever. Never throws — it runs on the terminal path, where an exception
/// would cost the exit event too.
private void emitWatchedFiles(const OutputSink[] sinks, in EventSource source, int exitCode) nothrow
{
	try
	{
		const workspace = environment.get(envWorkspace, defaultWorkspace);
		const agent = environment.get(envAgentName, "");
		const uploadCap = maxUploadBytes(environment.get(envMaxUploadBytes, ""));
		foreach (watch; parseWatches(environment.get(envWatch, "")))
		{
			const ev = watch.upload.url.length
				? uploadWatched(watch, workspace, agent, uploadCap,
					(url, body_, secret) => postUpload(url, body_, secret, exitCode))
				: readWatched(watch, workspace);
			if (!ev.isNull)
				emit(sinks, source, ev.get.toJson);
		}
	}
	catch (Exception e)
		logError("[watch] " ~ e.msg);
}

/// The upload cap `MAX_UPLOAD_BYTES` asks for, or the default when it is unset or not
/// a positive number — a typo must not turn every upload into `too-large`.
ulong maxUploadBytes(string configured) nothrow
{
	try
	{
		const cap = configured.to!ulong;
		return cap > 0 ? cap : defaultMaxUploadBytes;
	}
	catch (Exception)
		return defaultMaxUploadBytes;
}

unittest
{
	maxUploadBytes("").should.equal(defaultMaxUploadBytes);
	maxUploadBytes("1048576").should.equal(1_048_576);
	maxUploadBytes("0").should.equal(defaultMaxUploadBytes);
	maxUploadBytes("lots").should.equal(defaultMaxUploadBytes);
}

/// Archive the vendor's conversation state directory and POST it to the run's
/// conversation registry, so a later run can continue this one.
///
/// Saved under `pin` rather than the id being resumed: that is what makes this a
/// FORK — the run it continued is left intact and independently resumable, which is
/// what lets a caller rewind to an earlier run rather than only the latest.
///
/// Silent no-op unless the recipe declared a source, a pin, and the vendor reports a
/// state dir. Best-effort throughout: a failed save costs the NEXT run its continuity,
/// never this one its result.
private void saveConversation(string pin) nothrow
{
	try
	{
		const src = environment.get(envConversationSource, "");
		const dir = agentForModel(environment.get(envModel, "")).stateDir;

		if (src.length == 0 || pin.length == 0 || dir.length == 0)
			return;

		const home = environment.get("HOME", "");
		const path = home ~ "/" ~ dir;

		if (!path.exists)
			return;

		// Archived in-process rather than by shelling out to `tar`: this binary is
		// exec'd by the Station's OWN base image, and a supported base ships no tar
		// (amazonlinux:2023), where the spawn failed and the run still reported
		// success — continuity that saved nothing. The bytes stay binary throughout,
		// nowhere near a string or an event line.
		postConversation(src ~ "/" ~ pin, tarGz(collect(home, dir)));
	}
	catch (Exception e)
		logError("[conversation] save failed: " ~ e.msg);
}

/// Block until the agent's run is over, returning the exit code to report. The run
/// ends when the process exits on its own (the normal path — its real exit code is
/// used) or when the agent emits its terminal event but the process lingers. In the
/// latter case the process is given `grace` to exit cleanly, then SIGTERM and finally
/// SIGKILL force it down so the pod can terminate, and the code reflects the agent's
/// own success/failure rather than the signal that killed it. An agent that does
/// neither is forced down at `deadline` so the caller can still report a terminal event.
private int awaitOutcome(Duration grace, Duration deadline, AgentProcess agent)
{
	// Bounded by the run deadline: with neither an exit nor a terminal event this would
	// otherwise spin until the kubelet killed the pod at the Job's activeDeadlineSeconds,
	// taking the agentExit event with it and leaving downstream with no terminal at all.
	if (!waitOutcome(deadline, agent.processExited, agent.terminalSeen))
	{
		logError("[supervisor] run deadline expired with no terminal event; forcing the agent down");
		forceDown(grace, agent.processExited);
		return deadlineExitCode;
	}

	// The process exited on its own (the normal path, and the mock/Codex path):
	// its real exit code is authoritative.
	if (agent.processExited)
		return reportedExitCode(true, agent.processCode, agent.runOk, agent.terminalSeen);

	// The agent signalled it is done but the process is still up. Give it the grace
	// window to exit cleanly first — if it does, that exit code is still its own.
	if (waitFlag(agent.processExited, grace))
		return reportedExitCode(true, agent.processCode, agent.runOk, agent.terminalSeen);

	// It is lingering. Force it down so the pod can terminate. Any exit code now
	// reflects the signal we sent, not the agent's work, so the terminal event's
	// success/failure is authoritative.
	forceDown(grace, agent.processExited);
	return reportedExitCode(false, agent.processCode, agent.runOk, agent.terminalSeen);
}

/// Escalate SIGTERM -> SIGKILL until the agent is gone, allowing `grace` at each step.
void forceDown(Duration grace, ref bool processExited)
{
	if (g_childPid > 0)
		kill(g_childPid, SIGTERM);
	if (!waitFlag(processExited, grace) && g_childPid > 0)
		kill(g_childPid, SIGKILL);
	cast(void) waitFlag(processExited, grace);
}

/// Poll until the agent exits or emits its terminal event, bounded by `limit` when it is
/// positive (a non-positive limit means unbounded). True if either happened in time.
private bool waitOutcome(Duration limit, ref bool processExited, ref bool terminalSeen)
{
	Duration waited;
	while (!processExited && !terminalSeen && (limit <= Duration.zero || waited < limit))
	{
		sleep(pollInterval);
		waited += pollInterval;
	}
	return processExited || terminalSeen;
}

/// The exit code to report. A process that exited on its own (or within its grace
/// window) carries its own code, which is authoritative — except that an exit 0 after a
/// terminal event saying the run failed reports 1, for CLIs that exit 0 on a failed model
/// call (Pi's `--mode json`). A process we had to SIGTERM/SIGKILL exits with the
/// signal's code, which says nothing about the work — so the agent's own terminal-event
/// verdict (`runOk`) is authoritative there instead.
int reportedExitCode(bool exitedOnOwn, int processCode, bool runOk, bool terminalSeen) @safe pure nothrow
{
	if (!exitedOnOwn)
		return runOk ? 0 : 1;

	if (processCode == 0 && terminalSeen && !runOk)
		return 1;

	return readsAsSignal(processCode) ? 1 : processCode;
}

/// Whether the agent chose an exit code that whoever reads the pod would take for a signal.
/// gemini-cli exits with the HTTP status of a refused model call, so 429 ends as 173 and 503
/// as 247, the same code a SIGKILL leaves. Here the two still differ: a signal is a negative
/// wait status, or 128+1 to 128+15 from a shell, and no HTTP error ends on those.
private bool readsAsSignal(int processCode) @safe pure nothrow
{
	return processCode == 128 || processCode > 128 + SIGTERM;
}

/// Poll a shared `flag` up to `limit`, yielding between checks; true if it became set
/// within the window. Used both for "the process exited" and "the reader drained".
bool waitFlag(ref bool flag, Duration limit)
{
	Duration waited;
	while (!flag && waited < limit)
	{
		sleep(pollInterval);
		waited += pollInterval;
	}
	return flag;
}

/// A positive-millisecond duration read from `name`, falling back to `whenUnset` when
/// the variable is missing, non-numeric or non-positive.
Duration msFromEnv(string name, Duration whenUnset) nothrow
{
	try
	{
		const raw = environment.get(name, "");
		if (raw.length)
		{
			const ms = raw.to!long;
			if (ms > 0)
				return ms.msecs;
		}
	}
	catch (Exception)
	{
	}
	return whenUnset;
}

/// The terminal-event grace window from the environment, falling back to the
/// default when unset or unparseable.
Duration exitGraceFromEnv()
{
	return msFromEnv(envExitGraceMs, defaultExitGraceMs.msecs);
}

/// How long the exit waits for the sinks, from the environment, falling back to the
/// default when unset or unparseable.
Duration sinkFlushFromEnv() nothrow
{
	return msFromEnv(envSinkFlushMs, defaultSinkFlushMs.msecs);
}

/// What is left of the margin between the supervisor's deadline and the Job's once a
/// wedged agent has been forced down.
private enum deadlineFlushLimit = 5.seconds;

/// The flush limit for a run that ended with `code`. A run stopped at its deadline has
/// only the margin before the kubelet kills the pod, so it keeps the short wait; any
/// other run waits the `configured` time.
Duration finalFlushLimit(int code, Duration configured) @safe pure nothrow
{
	return code == deadlineExitCode && configured > deadlineFlushLimit ? deadlineFlushLimit : configured;
}

/// The run deadline from the environment. Absent or unparseable means no supervisor-side
/// deadline — the Job's activeDeadlineSeconds stays the only bound, which is the
/// pre-#48 behaviour and the right default for a supervisor run outside a Job.
Duration deadlineFromEnv()
{
	return msFromEnv(envDeadlineMs, Duration.zero);
}

/// An agent-phase `failed` event the supervisor itself raises (the agent never ran):
/// `not-found` when the binary is missing, `spawn` when the process can't start, `provider` when
/// `AGENT_PROVIDER` is unsupported.
LifecycleEvent agentFailed(string reason)
{
	LifecycleEvent ev = {phase: Phase.agent, status: Status.failed};
	ev.reason = reason;
	return ev;
}

/// The agent-phase terminal event: `succeeded` on a clean exit, `failed` otherwise,
/// either way carrying the agent's exit code so a hook can branch on it.
private LifecycleEvent agentExit(int code)
{
	LifecycleEvent ev = {
		phase: Phase.agent, status: code == 0 ? Status.succeeded : Status.failed
	};
	ev.exitCode = code;
	return ev;
}

version (unittest) import fluent.asserts;

@safe unittest
{
	// A process that exits on its own reports its real code, success or failure.
	reportedExitCode(true, 0, false, false).should.equal(0);
	reportedExitCode(true, 42, false, false).should.equal(42);
	// A process we had to kill: the signal's code is meaningless, so the terminal
	// event's verdict wins — 0 when the run succeeded, 1 when it failed.
	reportedExitCode(false, 137, true, false).should.equal(0);
	reportedExitCode(false, 137, false, false).should.equal(1);
}

unittest // an agent that exits 0 on its own after a failed terminal verdict reports 1
{
	// Pi exits 0 even when the model call failed; only its terminal event says so.
	const noTerminal = reportedExitCode(true, 0, false, false);
	const failedTerminal = reportedExitCode(true, 0, false, true);
	const okTerminal = reportedExitCode(true, 0, true, true);

	[failedTerminal, noTerminal, okTerminal].should.equal([1, 0, 0]);
}

unittest
{
	import std.algorithm.iteration : map;

	// Exits 144, 173, 244 and 247 of the agent's own (gemini-cli's HTTP 400, 429, 500 and 503) are reported as 1.
	[144, 173, 244, 247].map!(code => reportedExitCode(true, code, false, false)).should.equal([1, 1, 1, 1]);
}

unittest
{
	import std.algorithm.iteration : map;

	// Exits 130, 137 and 143, a shell's word for a signal, and the wait statuses -9 and -15 are reported unchanged.
	[130, 137, 143, -9, -15].map!(code => reportedExitCode(true, code, false, false)).should.equal([130, 137, 143, -9, -15]);
}

unittest
{
	import std.algorithm.iteration : map;

	// Exits 127 and 128 sit on the two sides of the rule: 127 is reported unchanged, 128 as 1.
	[127, 128].map!(code => reportedExitCode(true, code, false, false)).should.equal([127, 1]);
}

unittest
{
	// agentExit maps the code to succeeded/failed and carries the code.
	auto ok = agentExit(0);
	ok.status.should.equal(Status.succeeded);
	ok.exitCode.get.should.equal(0);

	auto bad = agentExit(3);
	bad.phase.should.equal(Phase.agent);
	bad.status.should.equal(Status.failed);
	bad.exitCode.get.should.equal(3);
}

unittest
{
	// An outcome already reached returns at once, without waiting the limit out.
	bool exited = true;
	bool terminal = false;
	waitOutcome(1.msecs, exited, terminal).should.equal(true);

	exited = false;
	terminal = true;
	waitOutcome(1.msecs, exited, terminal).should.equal(true);
}

unittest
{
	// A deadline kill still reports a terminal event, and it reports failure carrying
	// the timeout code — the run produced no verdict of its own (#48).
	auto ev = agentExit(deadlineExitCode);
	ev.phase.should.equal(Phase.agent);
	ev.status.should.equal(Status.failed);
	ev.exitCode.get.should.equal(124);
}

unittest
{
	// agentFailed is an agent-phase failure the supervisor raises itself, carrying the slug.
	auto ev = agentFailed("not-found");
	ev.phase.should.equal(Phase.agent);
	ev.status.should.equal(Status.failed);
	ev.reason.should.equal("not-found");
}

unittest
{
	scope (exit)
		environment.remove(envExitGraceMs);

	// A positive value parses to that many milliseconds.
	environment[envExitGraceMs] = "1234";
	exitGraceFromEnv().should.equal(1234.msecs);

	// Unset, non-numeric, and non-positive all fall back to the default.
	environment.remove(envExitGraceMs);
	exitGraceFromEnv().should.equal(defaultExitGraceMs.msecs);
	environment[envExitGraceMs] = "abc";
	exitGraceFromEnv().should.equal(defaultExitGraceMs.msecs);
	environment[envExitGraceMs] = "0";
	exitGraceFromEnv().should.equal(defaultExitGraceMs.msecs);
}

unittest
{
	scope (exit)
		environment.remove(envSinkFlushMs);

	// A positive value is the flush limit in milliseconds.
	environment[envSinkFlushMs] = "250";
	sinkFlushFromEnv().should.equal(250.msecs);

	// Unset, non-numeric and non-positive all fall back to the one-minute default.
	environment.remove(envSinkFlushMs);
	sinkFlushFromEnv().should.equal(60.seconds);
	environment[envSinkFlushMs] = "abc";
	sinkFlushFromEnv().should.equal(60.seconds);
	environment[envSinkFlushMs] = "0";
	sinkFlushFromEnv().should.equal(60.seconds);
	environment[envSinkFlushMs] = "-5";
	sinkFlushFromEnv().should.equal(60.seconds);
}

unittest
{
	// A run that ended on its own waits the configured time for its sinks.
	finalFlushLimit(0, 60.seconds).should.equal(60.seconds);
	finalFlushLimit(1, 60.seconds).should.equal(60.seconds);
	// One stopped at the deadline has only the margin before the Job's own deadline.
	finalFlushLimit(deadlineExitCode, 60.seconds).should.equal(5.seconds);
	// A shorter configured limit is kept there too.
	finalFlushLimit(deadlineExitCode, 300.msecs).should.equal(300.msecs);
}

unittest
{
	scope (exit)
		environment.remove(envDeadlineMs);

	// A positive value is the run deadline; a 30-minute Job window renders 1_790_000.
	environment[envDeadlineMs] = "1790000";
	deadlineFromEnv().should.equal(1_790_000.msecs);

	// Unset, non-numeric and non-positive mean no supervisor-side deadline, leaving the
	// Job's activeDeadlineSeconds as the only bound.
	environment.remove(envDeadlineMs);
	deadlineFromEnv().should.equal(Duration.zero);
	environment[envDeadlineMs] = "abc";
	deadlineFromEnv().should.equal(Duration.zero);
	environment[envDeadlineMs] = "-1";
	deadlineFromEnv().should.equal(Duration.zero);
}

unittest // adoptProviderEnv sets CLAUDE_CODE_USE_FOUNDRY to 1 for model claude-sonnet-4-6 on provider foundry
{
	scope (exit)
	{
		environment.remove(envModel);
		environment.remove(envProvider);
		environment.remove("CLAUDE_CODE_USE_FOUNDRY");
	}

	environment[envModel] = "claude-sonnet-4-6";
	environment[envProvider] = "foundry";
	environment.remove("CLAUDE_CODE_USE_FOUNDRY");

	adoptProviderEnv();

	environment.get("CLAUDE_CODE_USE_FOUNDRY", "").should.equal("1");
}

unittest
{
	// #128: once the agent is reaped its pid may be reused, so nothing may signal it.
	auto agent = new AgentProcess(["true"], false, "claude", (string) nothrow {});
	waitFlag(agent.processExited, 5000.msecs).should.equal(true);
	g_childPid.should.equal(0);
}

unittest
{
	// #128: a SIGTERM that lands before the agent's pid is known still reaches the agent.
	forwardSignal(SIGTERM);
	auto agent = new AgentProcess(["sleep", "30"], false, "claude", (string) nothrow {});
	waitFlag(agent.processExited, 5000.msecs).should.equal(true);
}
