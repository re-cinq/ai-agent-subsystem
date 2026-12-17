module watchpoll;

import core.time : Duration, MonoTime, seconds;
import std.datetime.systime : Clock;
import std.datetime.timezone : UTC;
import std.exception : enforce;
import vibe.data.json : Json, parseJsonString;
import std.algorithm.searching : find;
import std.range.primitives : empty, front;
import std.random : uniform;

import vibe.core.core : runTask, sleep;
import vibe.core.log : logError, logInfo;

import agentcore.core.types : Phase;
import agentcore.crds.agent : Agent;
import agentcore.kube.jsonbody : parseAgent;
import agentcore.kube.kubeclient : NotFound;
import agentcore.reconcile.prune : agentsToPrune;
import agentcore.reconcile.reconcile_driver : BatchConfig, RealtimeConfig, reconcileAgent, ReconcileEffect,
	resourceVersionByName;

import cache : AgentCache;
import httpkube : AgentInformerClient, WatchExpired;
import leaderelection : Leadership;
import metrics : recordAgentsByPhase, recordReconcile, recordResync, recordWatchReconnect;
import readiness : Readiness;
import runmetrics : recordRunEffect;

/// A decoded line from the Agent watch stream.
struct WatchEvent
{
	string type; /// ADDED, MODIFIED, DELETED, BOOKMARK, ERROR, or "" when unparseable
	Agent agent; /// the parsed object (empty for non-object events)
	string resourceVersion; /// object.metadata.resourceVersion
	int statusCode; /// for ERROR events: the Status object's `code` (e.g. 410 Gone)
	bool parsed; /// whether the object body deserialized cleanly into `agent`
}

/// Decode one `{"type":...,"object":{...}}` watch line. A malformed line yields
/// an empty event (type "") the loop ignores rather than crashing on.
WatchEvent parseWatchLine(string line)
{
	WatchEvent event;
	Json document;
	try
		document = parseJsonString(line);
	catch (Exception)
		return event;

	if (document.type != Json.Type.object)
		return event;

	if (auto type = "type" in document)
		if (type.type == Json.Type.string)
			event.type = type.get!string;

	if (auto object = "object" in document)
	{
		event.resourceVersion = resourceVersionOf(*object);
		event.statusCode = statusCodeOf(*object);
		// A type-mismatched field (e.g. a stored Agent whose status.exitCode is a
		// string) makes fromJson throw. Contain it here — per this function's
		// contract a bad object yields an empty agent, not an exception that
		// escapes into the watch delegate and wedges the loop on a replayed event.
		try
		{
			event.agent = parseAgent(*object);
			event.parsed = true;
		}
		catch (Exception error)
		{
			logError("watch: dropping unparseable object: %s", error.msg);
			event.agent = Agent.init;
		}
		// Keep the name reachable for cache eviction even when the body failed to
		// parse, so a DELETED for a malformed object still evicts.
		if (event.agent.metadata.name.length == 0)
			event.agent.metadata.name = nameOf(*object);
	}

	return event;
}

private string nameOf(Json object)
{
	if (object.type != Json.Type.object)
		return "";
	if (auto meta = "metadata" in object)
		if (meta.type == Json.Type.object)
			if (auto name = "name" in *meta)
				if (name.type == Json.Type.string)
					return name.get!string;
	return "";
}

private string resourceVersionOf(Json object)
{
	if (object.type != Json.Type.object)
		return "";
	if (auto meta = "metadata" in object)
		if (meta.type == Json.Type.object)
			if (auto rv = "resourceVersion" in *meta)
				if (rv.type == Json.Type.string)
					return rv.get!string;
	return "";
}

/// The `code` of an ERROR event's Status object (e.g. 410 when the watch's
/// resourceVersion is too old). 0 for normal events, which carry no `code`.
private int statusCodeOf(Json object)
{
	if (object.type != Json.Type.object)
		return 0;
	if (auto code = "code" in object)
		if (code.type == Json.Type.int_)
			return cast(int) code.get!long;
	return 0;
}

/// What every reconcile needs beyond the cluster: the image whose init container injects
/// the runtime, how batch-executed Agents run, and when their in-flight batches are polled.
struct ControlSettings
{
	string agentImage;
	BatchConfig batch;
	BatchPollClock batchPolls;
	RealtimeConfig realtime;

	this(string agentImage, BatchConfig batch = BatchConfig.init, Duration batchPollInterval = 60.seconds,
		RealtimeConfig realtime = RealtimeConfig.init)
	{
		this.agentImage = agentImage;
		this.batch = batch;
		this.batchPolls = new BatchPollClock(batchPollInterval);
		this.realtime = realtime;
	}
}

/// When each in-flight batch Agent was last reconciled, so its batch is polled once per
/// interval rather than on every watch event and poll pass.
final class BatchPollClock
{
	private Duration interval;
	private MonoTime[string] lastPolled;

	this(Duration interval)
	{
		this.interval = interval;
	}

	/// Whether `agent` is due at `now`; a due in-flight batch is stamped as polled at `now`.
	bool due(const Agent agent, MonoTime now)
	{
		const name = agent.metadata.name;
		if (!batchPollDue(agent, lastPolled.get(name, MonoTime.init), now, interval))
			return false;
		lastPolled[name] = now;
		return true;
	}

	/// Drop a deleted Agent's last poll time.
	void forget(string name)
	{
		lastPolled.remove(name);
	}
}

/// The controller's reconcile engine: a low-latency informer watch plus an
/// independent ~15s safety-net poll, sharing one in-memory cache and running as two
/// vibe tasks. The watch resumes from the last resourceVersion (no full replay) and
/// applies each change to the cache; the poll does a full paginated LIST that
/// refreshes the cache and reconciles every Agent, catching anything the watch
/// never delivered. Concurrency counts and history pruning read the cache rather
/// than re-listing per reconcile, so reconcile work is O(changed). Only the Lease
/// holder reconciles, so standbys stay idle.
void runControlLoop(AgentInformerClient client, string ns, ControlSettings settings, Leadership leadership,
	Readiness readiness = null) nothrow
{
	auto cache = new AgentCache;
	runTask(() nothrow { pollLoop(client, ns, settings, leadership, cache, readiness); });
	informLoop(client, ns, settings, leadership, cache);
}

/// The low-latency path: seed the cache + resourceVersion with one LIST, then watch
/// from it, applying each change to the cache and reconciling it. A normal watch
/// close resumes from the last resourceVersion seen (no re-list); a 410 Gone forces
/// a fresh LIST + resync. Losing leadership resets the cursor so a replica that
/// (re)acquires the Lease starts clean. The ~15s poll is the safety net behind this
/// — it, not a timer here, guarantees an event the watch missed is still picked up.
private void informLoop(AgentInformerClient client, string ns, ControlSettings settings, Leadership leadership,
	AgentCache cache) nothrow
{
	string resourceVersion;
	bool firstWatch = true;
	int errorAttempt = 0;
	for (;;)
	{
		if (!leadership.isLeader)
		{
			resourceVersion = "";
			firstWatch = true;
			errorAttempt = 0;
			backoff(watchBackoffBaseSeconds);
			continue;
		}
		try
		{
			if (resourceVersion.length == 0)
				resourceVersion = sync(client, ns, settings, cache, leadership);
			if (!firstWatch)
				recordWatchReconnect();
			firstWatch = false;
			watchFrom(client, ns, settings, leadership, cache, resourceVersion);
			errorAttempt = 0;
			backoff(watchBackoffBaseSeconds);
		}
		catch (WatchExpired expired)
		{
			logInfo("watch expired, resyncing: %s", expired.msg);
			resourceVersion = "";
			errorAttempt = 0;
			backoff(watchBackoffBaseSeconds);
		}
		// Throwable, not Exception: vibe-http raises an AssertError on a response it
		// treats as bodyless, and sync/watch drive that client — the same crash class
		// reconcileOne already contains (#88).
		catch (Throwable error)
		{
			// A real failure (API blip, TLS, 5xx): back off exponentially with jitter
			// instead of hammering a degraded API server every 2s.
			logError("inform: %s", error.msg);
			errorBackoff(++errorAttempt);
		}
	}
}

/// Full paginated LIST: replace the cache, reconcile every cached Agent once, and
/// return the list's resourceVersion for the watch to resume from.
private string sync(AgentInformerClient client, string ns, ControlSettings settings, AgentCache cache,
	Leadership leadership)
{
	auto page = client.listAllAgents(ns);
	cache.replaceAll(page.items);
	recordResync();
	logInfo("sync: %s agent(s) at resourceVersion %s", page.items.length, page.resourceVersion);
	pruneAllStations(client, ns, cache, leadership);
	reconcileAll(client, ns, settings, cache, leadership);
	return page.resourceVersion;
}

/// Every distinct `spec.stationRef` among `agents`, in first-seen order. Pure so
/// the prune sweep's fan-out is unit-testable.
string[] distinctStationRefs(const Agent[] agents) @safe pure nothrow
{
	string[] refs;
	outer: foreach (ref agent; agents)
	{
		if (agent.spec.stationRef.length == 0)
			continue;
		foreach (existing; refs)
			if (existing == agent.spec.stationRef)
				continue outer;
		refs ~= agent.spec.stationRef;
	}
	return refs;
}

/// Enforce every Station's history limits over the freshly-synced cache BEFORE the
/// reconcile pass walks it. `pruneHistory` fires only on a run's
/// terminal TRANSITION, so CRs that are already terminal at startup are invisible to
/// it: a controller that keeps dying never completes a run, the pile grows with every
/// restart, and every startup sync gets slower — 2,657 accumulated CRs took a
/// production controller into CrashLoopBackOff. Pruning first shrinks the inventory
/// to the configured limits regardless of how it got big. One Station's failure must
/// not strand the sweep for the rest, so errors are contained per Station.
private void pruneAllStations(AgentInformerClient client, string ns, AgentCache cache,
	Leadership leadership)
{
	auto agents = cache.snapshot();
	foreach (stationRef; distinctStationRefs(agents))
	{
		// Losing leadership mid-sweep must stop us deleting from a now-stale cache,
		// same as reconcileAll.
		if (!leadership.isLeader)
			return;
		try
		{
			const station = client.getStation(ns, stationRef);
			foreach (name; agentsToPrune(agents, stationRef,
					station.spec.successfulRunsHistoryLimit, station.spec.failedRunsHistoryLimit))
			{
				client.deleteAgent(ns, name, resourceVersionByName(agents, name));
				cache.remove(name);
			}
		}
		catch (NotFound)
		{
			// A run whose Station is gone has no limits to enforce; the reconcile pass
			// reports the missing ref.
		}
		catch (Throwable error) // contain vibe-level Errors too, as reconcileOne does (#88)
		{
			logError("prune %s: %s", stationRef, error.msg);
		}
	}
}

/// Watch from `cursor`, updating the cache and reconciling each change, and leave in
/// `cursor` the last resourceVersion seen, so the next watch resumes from it. The
/// cursor moves with every event and not when the stream ends: a stream that breaks
/// (a dropped connection, a TLS error) must not send the next watch back to where
/// this one started, because the events since would be handled a second time and an
/// ADDED of an Agent deleted since would get a Job again. A 410 ERROR event raises
/// WatchExpired so the caller resyncs.
private void watchFrom(AgentInformerClient client, string ns, ControlSettings settings, Leadership leadership,
	AgentCache cache, ref string cursor)
{
	client.watchAgents(ns, cursor, (string line) {
		if (!leadership.isLeader)
			return;
		auto event = parseWatchLine(line);
		enforce(event.type != "ERROR" || event.statusCode != 410,
			new WatchExpired("watch ERROR event: resourceVersion too old (410 Gone)"));
		switch (event.type)
		{
		case "ADDED":
		case "MODIFIED":
			// Only act on a cleanly-parsed object: a malformed body must not pollute
			// the cache with a name-only Agent that would then be reconciled. The poll
			// safety net still picks up the real object on its next full LIST.
			if (event.parsed)
			{
				cache.upsert(event.agent);
				cast(void) reconcileAdmitted(client, ns, event.agent.metadata.name, settings, cache);
			}
			break;
		case "DELETED":
			if (event.agent.metadata.name.length)
			{
				cache.remove(event.agent.metadata.name);
				settings.batchPolls.forget(event.agent.metadata.name);
			}
			break;
		default:
			break; // BOOKMARK only advances the cursor; unparseable lines are ignored
		}
		// After the event is handled, so one that failed half way is delivered again.
		if (event.resourceVersion.length)
			cursor = event.resourceVersion;
	});
}

/// `watchFrom` for a caller that only wants where the stream ended.
private string watch(AgentInformerClient client, string ns, ControlSettings settings, Leadership leadership,
	AgentCache cache, string resourceVersion)
{
	watchFrom(client, ns, settings, leadership, cache, resourceVersion);
	return resourceVersion;
}

/// Reconcile every cached Agent against the current snapshot — the pass `sync`
/// runs after refreshing the cache. Terminal Agents short-circuit with no I/O, so
/// this is O(actionable) API calls, not O(all).
private void reconcileAll(AgentInformerClient client, string ns, ControlSettings settings, AgentCache cache,
	Leadership leadership)
{
	auto agents = cache.snapshot();
	recordPhaseGauges(agents);
	foreach (agent; agents)
	{
		// A leadership loss mid-pass must stop us creating Jobs / issuing deletes from a
		// now-stale cache; the watch path already rechecks this per event.
		if (!leadership.isLeader)
			return;
		cast(void) reconcileAdmitted(client, ns, agent.metadata.name, settings, cache);
	}
}

/// Reconcile the cached Agent `name` holding the cache's admission lock, then record
/// the run it started or preempted in the cache. The status patch takes a watch round
/// trip to land there, so without this a burst of Pending Agents for a capacity-1
/// Station would all be admitted, whether by one poll pass or by the pass and the
/// watch interleaving. An Agent gone from the cache by the time the lock is ours is
/// skipped.
private ReconcileEffect reconcileAdmitted(AgentInformerClient client, string ns, string name,
	ControlSettings settings, AgentCache cache)
{
	cache.admission.lock();
	scope (exit)
		cache.admission.unlock();
	auto agents = cache.snapshot();
	auto current = agents.find!(agent => agent.metadata.name == name);
	if (current.empty)
		return ReconcileEffect.init;
	const effect = reconcileOne(client, ns, current.front, settings, agents);
	if (effect.startedRun)
		cache.markPhase(name, Phase.running);
	if (effect.preemptedAgent.length)
		cache.markPhase(effect.preemptedAgent, Phase.failed);
	return effect;
}

/// Safety-net poll: every ~15s do a full paginated LIST that refreshes the cache
/// and reconciles every Agent. This is what catches an Agent the watch never
/// delivered — a created/updated Agent whose event was missed or dropped — since
/// the cache-reading reconciles can only act on Agents the cache already holds. The
/// watch is the low-latency path; this is the guarantee.
private void pollLoop(AgentInformerClient client, string ns, ControlSettings settings, Leadership leadership,
	AgentCache cache, Readiness readiness = null) nothrow
{
	int syncFailures = 0;
	for (;;)
	{
		if (!leadership.isLeader)
		{
			// A standby does not reconcile, so it never wedges — don't hold it out
			// of readiness, and clear any streak from a previous leadership term.
			syncFailures = 0;
			markReconcileHealth(readiness, true);
		}
		else
			try
			{
				sync(client, ns, settings, cache, leadership);
				syncFailures = 0;
				markReconcileHealth(readiness, true);
			}
			catch (Throwable error) // contain vibe-level Errors too, as reconcileOne does (#88)
			{
				logError("poll: %s", error.msg);
				// A blip is fine; a leader whose poll keeps failing is wedged and must
				// drop out of readiness so a rollout stops cutting over to it.
				if (++syncFailures >= maxConsecutivePollFailures)
					markReconcileHealth(readiness, false);
			}

		backoff(15);
	}
}

/// How many consecutive poll syncs must fail before the leader is considered wedged
/// and drops out of readiness. At the ~15s poll cadence this is ~45s of a dead
/// reconcile before the replica reports not-ready — long enough to ride out a blip.
enum maxConsecutivePollFailures = 3;

private void markReconcileHealth(Readiness readiness, bool healthy) nothrow
{
	if (readiness !is null)
		readiness.reconcileHealth(healthy);
}

private ReconcileEffect reconcileOne(AgentInformerClient client, string ns, Agent agent, ControlSettings settings,
	const Agent[] cached) nothrow
{
	const start = MonoTime.currTime;
	try
	{
		if (!settings.batchPolls.due(agent, start))
			return ReconcileEffect.init;
		logInfo("reconcile %s (phase=%s)", agent.metadata.name, cast(string) agent.status.phase);
		const now = nowRfc3339();
		const effect = reconcileAgent(client, ns, agent, settings.agentImage, now, cached, settings.batch,
			settings.realtime);
		recordReconcile("success", elapsedSeconds(start));
		recordRunEffect(agent, effect, now);
		return effect;
	}
	// Contain a single Agent's reconcile — including library-level `Error`s, not just
	// `Exception`s — so one bad API interaction can never crash the HA controller. A
	// concrete case: vibe-http's HTTP client asserts (an `AssertError`) when reading
	// the body of a response it treats as bodyless; uncaught, it escaped this nothrow
	// boundary and killed the process. Log, count it, and let the next tick retry
	// (this is what controller-runtime does with a per-reconcile recover()).
	catch (Throwable error)
	{
		recordReconcile("error", elapsedSeconds(start));
		logError("reconcile %s: %s", agent.metadata.name, error.msg);
		return ReconcileEffect.init;
	}
}

/// Whether a reconcile of `agent` is due, given when its batch was `lastPolled`: an
/// in-flight batch (Running, not fallen back, not being deleted) is polled at most once per
/// `interval`, however often the watch and poll loops reach it; every other Agent is due.
bool batchPollDue(const Agent agent, MonoTime lastPolled, MonoTime now, Duration interval) @safe pure nothrow
{
	const inFlight = agent.status.phase == Phase.running && agent.status.batchId.length > 0
		&& !agent.status.batchFallback && agent.metadata.deletionTimestamp.length == 0;
	return !inFlight || now - lastPolled >= interval;
}

/// Tally how many Agents sit in each phase right now, for the agents-by-phase
/// gauge. Every phase is set each poll (including 0) so a drained phase decays
/// instead of holding its last non-zero reading.
private void recordPhaseGauges(Agent[] agents) nothrow
{
	static immutable Phase[] phases = [Phase.pending, Phase.running, Phase.succeeded, Phase.failed];
	foreach (phase; phases)
		recordAgentsByPhase(cast(string) phase, countInPhase(agents, phase));
}

/// Count how many of `agents` sit in `phase`. Pure so the tally is unit-testable
/// apart from the metrics side effect `recordPhaseGauges` wraps around it.
size_t countInPhase(const Agent[] agents, Phase phase) @safe pure nothrow
{
	size_t count;
	foreach (ref agent; agents)
		if (agent.status.phase == phase)
			count++;
	return count;
}

private double elapsedSeconds(MonoTime start) nothrow
{
	return (MonoTime.currTime - start).total!"nsecs" / 1e9;
}

private void backoff(int secs) nothrow
{
	try
		sleep(secs.seconds);
	catch (Exception)
	{
	}
}

/// Base and cap (seconds) for the inform loop's error backoff.
enum watchBackoffBaseSeconds = 2;
enum watchBackoffCapSeconds = 60;

/// Exponential backoff ceiling for the Nth consecutive error: base * 2^attempt,
/// capped at `cap`. Pure so the schedule is testable; the loop layers jitter on top
/// (a random delay up to the ceiling) so replicas don't retry in lockstep.
int backoffCeiling(int attempt, int base, int cap) @safe pure nothrow
{
	long delay = base;
	foreach (_; 0 .. attempt)
	{
		delay *= 2;
		if (delay >= cap)
			return cap;
	}
	return cast(int) delay;
}

/// Sleep before retrying after `attempt` consecutive errors: at least the base
/// delay, plus jitter up to the exponential ceiling, so a persistent failure backs
/// off instead of hot-looping and N replicas don't synchronize their retries.
private void errorBackoff(int attempt) nothrow
{
	const ceiling = backoffCeiling(attempt, watchBackoffBaseSeconds, watchBackoffCapSeconds);
	int secs = ceiling;
	try
		secs = watchBackoffBaseSeconds + uniform(0, ceiling - watchBackoffBaseSeconds + 1);
	catch (Exception)
	{
	}
	backoff(secs);
}

/// The current UTC time as an RFC3339 timestamp.
string nowRfc3339()
{
	return Clock.currTime(UTC()).toISOExtString();
}

version (unittest) import fluent.asserts;

@safe unittest
{
	// Exponential growth from the base, doubling each attempt, capped.
	backoffCeiling(0, 2, 60).should.equal(2);
	backoffCeiling(1, 2, 60).should.equal(4);
	backoffCeiling(2, 2, 60).should.equal(8);
	backoffCeiling(3, 2, 60).should.equal(16);
	// Past the cap it stays at the cap, never unbounded.
	backoffCeiling(10, 2, 60).should.equal(60);
	backoffCeiling(100, 2, 60).should.equal(60);
}

unittest
{
	auto event = parseWatchLine(
		`{"type":"ADDED","object":{"metadata":{"name":"run-1","resourceVersion":"42"},` ~
			`"spec":{"stationRef":"s"},"status":{"phase":"Pending"}}}`);
	event.type.should.equal("ADDED");
	event.agent.metadata.name.should.equal("run-1");
	event.resourceVersion.should.equal("42");

	parseWatchLine("not json").type.should.equal("");
}

unittest
{
	// A 410 ERROR event exposes the Status code so the loop resyncs.
	auto expired = parseWatchLine(`{"type":"ERROR","object":{"kind":"Status","code":410}}`);
	expired.type.should.equal("ERROR");
	expired.statusCode.should.equal(410);

	// A DELETED event still carries the object name for cache eviction.
	auto deleted = parseWatchLine(
		`{"type":"DELETED","object":{"metadata":{"name":"run-9","resourceVersion":"77"}}}`);
	deleted.type.should.equal("DELETED");
	deleted.agent.metadata.name.should.equal("run-9");
	deleted.resourceVersion.should.equal("77");
}

unittest
{
	// A type-mismatched field (exitCode is int; here it is a string) makes the typed
	// parse throw. The line must still decode into an event the loop can act on —
	// type, resourceVersion and name intact — rather than throwing into the watch
	// delegate and wedging the loop on a replayed event.
	auto poisoned = parseWatchLine(
		`{"type":"MODIFIED","object":{"metadata":{"name":"run-3","resourceVersion":"99"},` ~
			`"status":{"exitCode":"boom"}}}`);
	poisoned.type.should.equal("MODIFIED");
	poisoned.resourceVersion.should.equal("99");
	poisoned.agent.metadata.name.should.equal("run-3");

	// A DELETED for an otherwise-malformed object still exposes the name to evict.
	auto deletedBad = parseWatchLine(
		`{"type":"DELETED","object":{"metadata":{"name":"run-4"},"status":{"exitCode":"boom"}}}`);
	deletedBad.type.should.equal("DELETED");
	deletedBad.agent.metadata.name.should.equal("run-4");
}

unittest
{
	Agent pending, runningOne, runningTwo, succeeded;
	pending.status.phase = Phase.pending;
	runningOne.status.phase = Phase.running;
	runningTwo.status.phase = Phase.running;
	succeeded.status.phase = Phase.succeeded;
	const agents = [pending, runningOne, runningTwo, succeeded];

	countInPhase(agents, Phase.running).should.equal(2);
	countInPhase(agents, Phase.pending).should.equal(1);
	countInPhase(agents, Phase.succeeded).should.equal(1);
	countInPhase(agents, Phase.failed).should.equal(0);
}

version (unittest)
{
	import agentcore.crds.agent_definition : AgentDefinition;
	import agentcore.crds.station : Station;
	import agentcore.kube.jobspec : labelAgentDefinition, labelStation;
	import agentcore.kube.jsonbody : AgentListPage;
	import agentcore.kube.kubeclient : KubeClient, NotFound, PodResult;
	import agentcore.reconcile.reconcile : JobOutcome;

	/// A fake informer that scripts a LIST page and a watch stream, records the reconcile
	/// actions the driver takes, and lets a test drive `sync`/`watch`/`reconcileAll`
	/// without a real API server — the seam the leader election already models.
	private final class FakeInformerClient : AgentInformerClient
	{
		AgentListPage listPage;
		string[] watchLines;
		Exception watchBreaksWith; /// when set, the stream breaks with it after its lines, as a dropped connection does
		Station station;
		AgentDefinition definition;
		Leadership flipLeaderOnCreate; /// when set, leadership drops after the first createJob
		bool stationMissing; /// when set, getStation throws NotFound
		Duration createDelay; /// how long createJob yields, as a real API call does

		Json[] createdJobs;
		string[] patchedNames;
		string[] deletedAgents;

		AgentListPage listAllAgents(string ns)
		{
			return listPage;
		}

		void watchAgents(string ns, string resourceVersion, scope void delegate(string) onLine)
		{
			foreach (line; watchLines)
				onLine(line);
			if (watchBreaksWith !is null)
				throw watchBreaksWith;
		}

		Station getStation(string ns, string name)
		{
			if (stationMissing)
				throw new NotFound("station " ~ name ~ " not found");
			return station;
		}

		AgentDefinition getAgentDefinition(string ns, string name)
		{
			return definition;
		}

		void createJob(string ns, Json job)
		{
			createdJobs ~= job;
			if (createDelay > Duration.zero)
				sleep(createDelay);
			if (flipLeaderOnCreate !is null)
				flipLeaderOnCreate.isLeader = false;
		}

		void createPodDisruptionBudget(string ns, Json budget)
		{
		}

		JobOutcome jobOutcome(string ns, string jobName)
		{
			return JobOutcome.init;
		}

		void patchAgentStatus(string ns, string name, Json patch)
		{
			patchedNames ~= name;
		}

		void patchAgent(string ns, string name, Json patch)
		{
		}

		void deleteAgent(string ns, string name, string resourceVersion = "")
		{
			deletedAgents ~= name;
		}

		string podNameForJob(string ns, string jobName)
		{
			return "";
		}

		PodResult podResult(string ns, string podName)
		{
			return PodResult.init;
		}

		string secretValue(string ns, string name, string key)
		{
			throw new NotFound("secret " ~ name ~ " not found");
		}
	}

	/// A Pending Agent already labelled with its Station and the AgentDefinition "def".
	private Agent pendingRun(string name, string stationRef)
	{
		Agent agent;
		agent.metadata.name = name;
		agent.metadata.labels = [labelStation: stationRef, labelAgentDefinition: "def"];
		agent.spec.stationRef = stationRef;
		agent.status.phase = Phase.pending;
		return agent;
	}

	private Agent terminalRun(string name, string stationRef, Phase phase, string completedAt)
	{
		Agent agent;
		agent.metadata.name = name;
		agent.spec.stationRef = stationRef;
		agent.status.phase = phase;
		agent.status.completedAt = completedAt;
		return agent;
	}

	private FakeInformerClient stationClient()
	{
		auto client = new FakeInformerClient;
		client.station.metadata.name = "stn";
		client.station.spec.agentDefRef = "def";
		client.station.spec.template_ = parseJsonString(
			`{"spec":{"containers":[{"name":"agent","image":"node:22"}]}}`);
		client.definition.spec.model = "claude-sonnet-4-6";
		client.definition.spec.prompt = "go";
		return client;
	}
}

unittest
{
	// A single poll pass admits only up to the Station's limit even when a burst of
	// Pending Agents all arrive before any status patch round-trips through the cache:
	// the pass counts the runs it starts. Three pending, maxConcurrentRuns 1 -> one Job.
	auto client = stationClient();
	client.station.spec.maxConcurrentRuns = 1;
	client.listPage = AgentListPage(
		[pendingRun("r1", "stn"), pendingRun("r2", "stn"), pendingRun("r3", "stn")], "100", "");

	auto leadership = new Leadership;
	leadership.isLeader = true;
	auto cache = new AgentCache;
	sync(client, "ai-agents", ControlSettings("img"), cache, leadership);

	client.createdJobs.length.should.equal(1);
}

unittest
{
	import core.time : msecs;
	import vibe.core.core : runTask;

	// #135: the poll pass and the watch run as separate fibers. While the pass waits on
	// r1's Job create, a watch event for r2 must not admit it against a cache that still
	// shows r1 Pending: one Job on a capacity-1 Station, not two.
	auto client = stationClient();
	client.station.spec.maxConcurrentRuns = 1;
	client.createDelay = 20.msecs;
	client.watchLines = [
		`{"type":"ADDED","object":{"metadata":{"name":"r2","resourceVersion":"2",` ~
			`"labels":{"agents.re-cinq.com/station":"stn","agents.re-cinq.com/agent-definition":"def"}},` ~
			`"spec":{"stationRef":"stn"},"status":{"phase":"Pending"}}}`,
	];

	auto leadership = new Leadership;
	leadership.isLeader = true;
	auto cache = new AgentCache;
	cache.upsert(pendingRun("r1", "stn"));
	auto settings = ControlSettings("img");

	auto poll = runTask(() nothrow {
		try
			reconcileAll(client, "ai-agents", settings, cache, leadership);
		catch (Exception)
		{
		}
	});
	auto watcher = runTask(() nothrow {
		try
			cast(void) watch(client, "ai-agents", settings, leadership, cache, "1");
		catch (Exception)
		{
		}
	});
	poll.join();
	watcher.join();

	client.createdJobs.length.should.equal(1);
}

unittest
{
	import core.time : msecs;
	import vibe.core.core : runTask;
	import agentcore.crds.enums : ConcurrencyPolicy;

	// #70: the poll pass and the watch reconcile the same Pending Agent at once on a Replace
	// Station: one preemption of the running run and one Job, not two of each.
	auto client = stationClient();
	client.station.spec.concurrencyPolicy = ConcurrencyPolicy.replace;
	client.createDelay = 20.msecs;
	client.watchLines = [
		`{"type":"MODIFIED","object":{"metadata":{"name":"run-new","resourceVersion":"3",` ~
			`"labels":{"agents.re-cinq.com/station":"stn","agents.re-cinq.com/agent-definition":"def"}},` ~
			`"spec":{"stationRef":"stn"},"status":{"phase":"Pending"}}}`,
	];

	auto running = pendingRun("run-old", "stn");
	running.status.phase = Phase.running;
	running.status.startedAt = "2026-06-22T10:00:00Z";
	auto leadership = new Leadership;
	leadership.isLeader = true;
	auto cache = new AgentCache;
	cache.upsert(running);
	cache.upsert(pendingRun("run-new", "stn"));
	auto settings = ControlSettings("img");

	auto poll = runTask(() nothrow {
		try
			reconcileAll(client, "ai-agents", settings, cache, leadership);
		catch (Exception)
		{
		}
	});
	auto watcher = runTask(() nothrow {
		try
			cast(void) watch(client, "ai-agents", settings, leadership, cache, "1");
		catch (Exception)
		{
		}
	});
	poll.join();
	watcher.join();

	client.deletedAgents.should.equal(["run-old"]);
	client.createdJobs.length.should.equal(1);
}

unittest
{
	// Losing leadership mid-pass stops the sweep: the first start flips leadership, so
	// the remaining Pending Agents in the same pass are not reconciled.
	auto client = stationClient(); // unlimited concurrency: without the guard all 3 start
	client.listPage = AgentListPage(
		[pendingRun("r1", "stn"), pendingRun("r2", "stn"), pendingRun("r3", "stn")], "100", "");

	auto leadership = new Leadership;
	leadership.isLeader = true;
	client.flipLeaderOnCreate = leadership;
	auto cache = new AgentCache;
	sync(client, "ai-agents", ControlSettings("img"), cache, leadership);

	client.createdJobs.length.should.equal(1);
}

unittest
{
	// The watch keeps the cache current: an ADDED upserts, a DELETED evicts, and a
	// poison line (type-mismatched field) is dropped without throwing out of the watch.
	auto client = stationClient();
	client.watchLines = [
		`{"type":"ADDED","object":{"metadata":{"name":"a","resourceVersion":"2"},` ~
			`"spec":{"stationRef":"stn"},"status":{"phase":"Succeeded"}}}`,
		`{"type":"ADDED","object":{"metadata":{"name":"b","resourceVersion":"3"},` ~
			`"spec":{"stationRef":"stn"},"status":{"phase":"Succeeded"}}}`,
		`{"type":"MODIFIED","object":{"metadata":{"name":"c"},"status":{"exitCode":"boom"}}}`,
		`{"type":"DELETED","object":{"metadata":{"name":"a","resourceVersion":"4"}}}`,
	];

	auto leadership = new Leadership;
	leadership.isLeader = true;
	auto cache = new AgentCache;
	const last = watch(client, "ai-agents", ControlSettings("img"), leadership, cache, "1");

	cache.length.should.equal(1); // b remains; a added then deleted; c never upserted
	cache.snapshot()[0].metadata.name.should.equal("b");
	last.should.equal("4"); // resumes from the last resourceVersion seen
}

unittest
{
	// A stream that breaks keeps the place it reached: the next watch resumes after the
	// last event handled, and does not replay every event since the last LIST. Replayed,
	// an ADDED of an Agent deleted since is reconciled again and gets a Job nobody asked for.
	auto client = stationClient();
	client.watchLines = [
		`{"type":"ADDED","object":{"metadata":{"name":"a","resourceVersion":"2"},"spec":{"stationRef":"stn"}}}`,
		`{"type":"DELETED","object":{"metadata":{"name":"a","resourceVersion":"3"}}}`,
	];
	client.watchBreaksWith = new Exception("Peeking TLS stream");

	auto leadership = new Leadership;
	leadership.isLeader = true;
	auto cache = new AgentCache;
	string cursor = "1";
	try
		watchFrom(client, "ai-agents", ControlSettings("img"), leadership, cache, cursor);
	catch (Exception)
	{
	}

	cursor.should.equal("3");
}

unittest
{
	// A 410 ERROR event raises WatchExpired so the inform loop resyncs from a fresh LIST.
	auto client = stationClient();
	client.watchLines = [`{"type":"ERROR","object":{"kind":"Status","code":410}}`];

	auto leadership = new Leadership;
	leadership.isLeader = true;
	auto cache = new AgentCache;
	watch(client, "ai-agents", ControlSettings("img"), leadership, cache, "1").should.throwException!WatchExpired;
}

unittest
{
	// Distinct refs in first-seen order; runs with no stationRef are skipped.
	Agent a = pendingRun("r1", "stn-a");
	Agent b = pendingRun("r2", "stn-b");
	Agent c = pendingRun("r3", "stn-a");
	Agent orphan = pendingRun("r4", "");

	distinctStationRefs([a, b, c, orphan]).should.equal(["stn-a", "stn-b"]);
	distinctStationRefs([]).length.should.equal(0);
}

unittest
{
	// Startup sync prunes ALREADY-terminal runs over the Station's history limits
	// before reconciling: none of these transitions this pass —
	// the transition-time pruneHistory would never touch them — yet the pile is cut
	// to the limits and the pruned names leave the cache. Success limit 1 keeps only
	// the newest succeeded run; the failed bucket is under its limit and untouched.
	auto client = stationClient();
	client.station.spec.successfulRunsHistoryLimit = 1;
	client.station.spec.failedRunsHistoryLimit = 3;
	client.listPage = AgentListPage([
		terminalRun("succ-old", "stn", Phase.succeeded, "2026-08-18T08:00:00Z"),
		terminalRun("succ-new", "stn", Phase.succeeded, "2026-08-18T10:00:00Z"),
		terminalRun("failed-one", "stn", Phase.failed, "2026-08-18T09:00:00Z"),
	], "100", "");

	auto leadership = new Leadership;
	leadership.isLeader = true;
	auto cache = new AgentCache;
	sync(client, "ai-agents", ControlSettings("img"), cache, leadership);

	client.deletedAgents.should.equal(["succ-old"]);
	cache.length.should.equal(2);
}

unittest
{
	// A missing Station leaves its runs alone and does not abort the sweep: the
	// reconcile pass owns reporting the missing ref.
	auto client = stationClient();
	client.stationMissing = true;
	client.listPage = AgentListPage([
		terminalRun("succ-1", "stn", Phase.succeeded, "2026-08-18T08:00:00Z"),
		terminalRun("succ-2", "stn", Phase.succeeded, "2026-08-18T09:00:00Z"),
		terminalRun("succ-3", "stn", Phase.succeeded, "2026-08-18T10:00:00Z"),
		terminalRun("succ-4", "stn", Phase.succeeded, "2026-08-18T11:00:00Z"),
	], "100", "");

	auto leadership = new Leadership;
	leadership.isLeader = true;
	auto cache = new AgentCache;
	sync(client, "ai-agents", ControlSettings("img"), cache, leadership);

	client.deletedAgents.length.should.equal(0);
	cache.length.should.equal(4);
}

unittest
{
	// Without leadership nothing is pruned — a standby must not delete from a cache
	// it is not reconciling.
	auto client = stationClient();
	client.station.spec.successfulRunsHistoryLimit = 0;
	auto cache = new AgentCache;
	cache.replaceAll([terminalRun("succ-1", "stn", Phase.succeeded, "2026-08-18T08:00:00Z")]);

	auto leadership = new Leadership;
	leadership.isLeader = false;
	pruneAllStations(client, "ai-agents", cache, leadership);

	client.deletedAgents.length.should.equal(0);
	cache.length.should.equal(1);
}

unittest // in-flight batch Agent polled 30s ago is not due at a 60s interval, 60s ago it is due
{
	Agent agent;
	agent.status.phase = Phase.running;
	agent.status.batchId = "msgbatch_1";
	const now = MonoTime.currTime;

	[batchPollDue(agent, now - 30.seconds, now, 60.seconds), batchPollDue(agent, now - 60.seconds, now, 60.seconds)]
		.should.equal([false, true]);
}

unittest // Pending, fallen-back and deleting batch Agents are due regardless of the last poll
{
	Agent pending;
	pending.status.batchId = "msgbatch_1";
	Agent fallback;
	fallback.status.phase = Phase.running;
	fallback.status.batchId = "msgbatch_1";
	fallback.status.batchFallback = true;
	Agent deleting;
	deleting.status.phase = Phase.running;
	deleting.status.batchId = "msgbatch_1";
	deleting.metadata.deletionTimestamp = "2026-06-22T12:00:00Z";
	const now = MonoTime.currTime;

	[batchPollDue(pending, now, now, 60.seconds), batchPollDue(fallback, now, now, 60.seconds),
		batchPollDue(deleting, now, now, 60.seconds)].should.equal([true, true, true]);
}
