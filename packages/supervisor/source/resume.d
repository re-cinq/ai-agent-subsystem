module resume;

import agentcore.output.lifecycle : LifecycleEvent, Phase, Status;

version (unittest) import fluent.asserts;

/// Raised once when the agent CLI could not continue the conversation it was handed and
/// the run starts a fresh one instead.
enum resumeFailed = LifecycleEvent(Phase.agent, Status.running, "conversation", "resume-failed");

/// How many output lines of a resuming agent are held back while its CLI has announced
/// no session. A CLI that writes more than this without one is taken to be running.
enum maxHeldLines = 256;

/// The output of an agent asked to continue a conversation, held back until its CLI
/// announces a session.
///
/// A CLI that cannot resume what it was handed — state another vendor's CLI wrote, a
/// transcript it cannot read, nothing restored at all — exits non-zero before it starts
/// a session, and says so in its own output. The supervisor then runs the agent again
/// without the resume, and a consumer must not take that refusal for the run's result.
/// So the lines of a resuming attempt wait here: a session announcement releases them in
/// order and lets every later line through, and a refused attempt's lines are dropped
/// from the stream (the caller logs them).
///
/// An attempt that resumes nothing holds nothing.
struct ResumeGate
{
	private bool holding;
	private bool dropped;
	private string[] held;

	/// A gate for an attempt that is `resuming` a conversation, or not.
	this(bool resuming) @safe pure nothrow
	{
		holding = resuming;
	}

	/// The lines to forward now that the agent wrote `line`, which `announcesSession`
	/// or not. Nothing while the attempt may still be refused, and nothing after `drop`.
	string[] admit(string line, bool announcesSession) @safe pure nothrow
	{
		if (dropped)
			return null;
		if (!holding)
			return [line];
		held ~= line;
		return announcesSession || held.length > maxHeldLines ? release() : null;
	}

	/// True when the attempt ended with exit `code` without its CLI ever starting a
	/// session: the resume was refused, and a fresh attempt may run in its place.
	bool refused(int code) const @safe pure nothrow
	{
		return holding && code != 0;
	}

	/// Every held line, in order, for an attempt that stands as the run's own: later
	/// lines pass straight through.
	string[] release() @safe pure nothrow
	{
		auto lines = held;
		held = null;
		holding = false;
		return lines;
	}

	/// Every held line, for the log, of an attempt that was refused: nothing it writes
	/// from now on is forwarded.
	string[] drop() @safe pure nothrow
	{
		auto lines = release();
		dropped = true;
		return lines;
	}
}

@safe unittest // an attempt that resumes nothing forwards every line at once
{
	auto gate = ResumeGate(false);
	gate.admit(`{"i":0}`, false).should.equal([`{"i":0}`]);
	gate.refused(1).should.equal(false);
}

@safe unittest // a resuming attempt holds its lines until the CLI announces a session
{
	auto gate = ResumeGate(true);
	gate.admit(`{"hook":1}`, false).length.should.equal(0);
	gate.admit(`{"session":1}`, true).should.equal([`{"hook":1}`, `{"session":1}`]);
	gate.admit(`{"i":0}`, false).should.equal([`{"i":0}`]);
}

@safe unittest // only a failure before any session is a refused resume
{
	auto refusedGate = ResumeGate(true);
	refusedGate.admit(`{"type":"result","is_error":true}`, false);
	[refusedGate.refused(1), refusedGate.refused(0)].should.equal([true, false]);

	auto resumed = ResumeGate(true);
	resumed.admit(`{"session":1}`, true);
	resumed.refused(1).should.equal(false);
}

@safe unittest // a refused attempt's lines are dropped, with whatever it writes later
{
	auto gate = ResumeGate(true);
	gate.admit(`{"type":"result","is_error":true}`, false);
	gate.drop().should.equal([`{"type":"result","is_error":true}`]);
	gate.admit(`{"late":1}`, true).length.should.equal(0);
}

@safe unittest // an attempt that ends without a session and stands gives its lines back
{
	auto gate = ResumeGate(true);
	gate.admit(`{"i":0}`, false);
	gate.release().should.equal([`{"i":0}`]);
	gate.admit(`{"i":1}`, false).should.equal([`{"i":1}`]);
}

@safe unittest // a CLI that keeps writing without a session is taken to be running
{
	auto gate = ResumeGate(true);
	foreach (i; 0 .. maxHeldLines)
		gate.admit("line", false).length.should.equal(0);
	gate.admit("line", false).length.should.equal(maxHeldLines + 1);
	gate.refused(1).should.equal(false);
}
