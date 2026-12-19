module httpkube;

import core.time : Duration, MonoTime, seconds;
import std.algorithm.iteration : filter;
import std.algorithm.searching : canFind;
import std.conv : to;
import std.exception : enforce;
import std.file : readText;
import vibe.data.json : Json, parseJsonString;
import std.string : strip;

import vibe.core.log : logError, logInfo;
import vibe.http.client : HTTPClientRequest, HTTPClientResponse, HTTPClientSettings, requestHTTP;
import vibe.inet.url : URL;
import vibe.http.common : HTTPMethod, httpMethodString;
import vibe.stream.operations : readAllUTF8, readLine;
import vibe.stream.tls : TLSContext;

import metrics : recordApiCall, recordJobCreated, recordStatusPatch;

import agentcore.crds.agent : Agent;
import agentcore.crds.agent_definition : AgentDefinition;
import agentcore.crds.agent_spawner : AgentSpawner;
import agentcore.crds.serialization : fromJson;
import agentcore.crds.station : Station;
import agentcore.kube.jobs : safeName;
import agentcore.kube.jobspec : agentContainerName, courierContainerName;
import agentcore.kube.jsonbody : AgentListPage, parseAgent, parseAgentDefinition, parseAgentListPage, parseJobOutcome,
	parseStation;
import agentcore.kube.kubeclient : KubeClient, NotFound, PodResult;
import agentcore.kube.outputcap : capOutput;
import agentcore.models.catalog : ModelCatalogClient, modelCatalogName;
import agentcore.reconcile.reconcile : JobOutcome;
import agentcore.spawner.spawner : SpawnerClient, spawnerLabel;

import agentcore.crds.api_group : crGroup, crVersion;

import incluster : ClusterConfig;
import webhook : WebhookCluster;


/// Defensive ceilings on how much a single API-server read may buffer, so a pathological
/// or malformed response can't grow controller memory without bound. A watch line carries
/// one object (etcd caps objects near 1.5 MiB); a LIST/GET body is one paginated page.
/// Exceeding the ceiling throws — the watch/poll loop then backs off and reconnects, the
/// same as any other read error, instead of reading unboundedly.
enum maxWatchLineBytes = 4 * 1024 * 1024;
enum maxResponseBytes = 64 * 1024 * 1024;

/// Server-side apply as the controller's field manager, taking over fields another manager set.
enum applyQuery = "?fieldManager=ai-agent-controller&force=true";
enum applyContentType = "application/apply-patch+yaml";

/// Last lines requested from a pod's log: a coarse cap on what crosses the wire.
/// The byte-accurate tail kept in status.output is enforced by `capOutput`.
enum logTailLines = 10_000;

/// Page size for the namespace LIST: the API server returns at most this many
/// Agents per response and a `continue` token for the next page, so a large
/// namespace is fetched in bounded chunks rather than one unbounded GET.
enum listPageLimit = 500;

/// Thrown by `watchAgents` when the API server rejects the watch's starting
/// resourceVersion as too old (HTTP 410 Gone) — the change history it would need
/// to replay has been compacted away. The control loop catches it and does a full
/// paginated re-list to resync before watching again.
class WatchExpired : Exception
{
	this(string message) @safe pure nothrow
	{
		super(message);
	}
}

/// The fields of a `coordination.k8s.io/v1` Lease the election loop reads back:
/// who holds it, when they last renewed, the resourceVersion (used as an
/// optimistic-concurrency precondition on writes), and the takeover count.
/// `exists` is false when no Lease has been created yet (the GET 404s).
struct LeaseRecord
{
	bool exists;
	string holder;
	string renewTime;
	string resourceVersion;
	int transitions;
}

/// The Agent informer operations the reconcile loop needs on top of `KubeClient`: the
/// full paginated LIST and the long-lived watch stream. Behind an interface so the
/// watch/poll orchestration (leadership gating, resync, cache upkeep, concurrency
/// accounting) is fake-testable — the same seam posture as `KubeClient`/`LeaseClient`.
/// The real vibe-d implementation is `HttpKubeClient`.
interface AgentInformerClient : KubeClient
{
	/// List every Agent in the namespace (following `continue` tokens), with the list's
	/// `resourceVersion` for the watch to resume from.
	AgentListPage listAllAgents(string ns);

	/// Watch the Agent collection from `resourceVersion`, invoking `onLine` for each
	/// streamed line until the server closes the connection.
	void watchAgents(string ns, string resourceVersion, scope void delegate(string line) onLine);
}

/// The Lease operations the leader-election loop needs, behind an interface so the
/// loop is fake-testable — the same seam posture as `KubeClient`. The real vibe-d
/// implementation is `HttpKubeClient`.
interface LeaseClient
{
	/// Read the election Lease; `exists` is false when none has been created yet.
	LeaseRecord getLease(string ns, string name);

	/// Create the Lease. True when we created it (201); false when another replica
	/// created it first (409).
	bool createLease(string ns, Json body);

	/// Merge-patch the Lease (renew or takeover). True when the write landed (200);
	/// false when our resourceVersion was stale (409) — another replica wrote first.
	bool patchLease(string ns, string name, Json body);
}

/// `KubeClient` over the Kubernetes API server, spoken with vibe's HTTP client:
/// bearer-token auth, the cluster CA added to the TLS trust store, and
/// merge-patch for the status subresource. The long-lived watch stream
/// (`watchAgents`) is controller-only and sits beside the interface.
final class HttpKubeClient : KubeClient, LeaseClient, AgentInformerClient, ModelCatalogClient, SpawnerClient,
	WebhookCluster
{
	private ClusterConfig config;
	private HTTPClientSettings settings; /// normal requests: short read timeout
	private HTTPClientSettings watchSettings; /// the watch long poll: read timeout > server-side close
	private string cachedToken; /// last good bearer token; re-read from the SA token file each request

	this(ClusterConfig config)
	{
		this.config = config;
		this.cachedToken = config.token;
		this.settings = makeSettings(config.caFile, apiReadTimeout);
		this.watchSettings = makeSettings(config.caFile, watchReadTimeout);
		// The connection pool is keyed by peer name, not by settings; naming the host keeps the
		// watch out of the pool whose connections carry the short read timeout.
		if (config.apiBase.length)
			this.watchSettings.tlsPeerName = URL(config.apiBase).host;
	}

	/// Build client settings with connect + read timeouts and the in-cluster CA, so a
	/// stalled API server fails fast instead of blocking the fiber forever.
	private static HTTPClientSettings makeSettings(string ca, Duration readTimeout)
	{
		auto s = new HTTPClientSettings;
		s.connectTimeout = apiConnectTimeout;
		s.readTimeout = readTimeout;
		if (ca.length == 0)
			return s;
		// A CA that fails to load leaves the handshake to fail with no reason given, so
		// say why here.
		s.tlsContextSetup = (TLSContext ctx) @safe nothrow {
			try
				() @trusted { ctx.useTrustedCertificateFile(ca); }();
			catch (Exception error)
				logError("loading the API server CA %s: %s", ca, error.msg);
		};
		return s;
	}

	override Station getStation(string ns, string name)
	{
		return parseStation(getJson(crUrl(ns, "stations", name), "Station " ~ name));
	}

	override AgentDefinition getAgentDefinition(string ns, string name)
	{
		return parseAgentDefinition(getJson(crUrl(ns, "agentdefinitions", name), "AgentDefinition " ~ name));
	}

	override void createJob(string ns, Json job)
	{
		if (send(HTTPMethod.POST, jobsUrl(ns), job, "application/json", [201, 409]) == 201)
			recordJobCreated();
	}

	override void createPodDisruptionBudget(string ns, Json budget)
	{
		send(HTTPMethod.POST, config.apiBase ~ "/apis/policy/v1/namespaces/" ~ ns ~ "/poddisruptionbudgets",
			budget, "application/json", [201, 409]);
	}

	override JobOutcome jobOutcome(string ns, string jobName)
	{
		return parseJobOutcome(getJson(jobUrl(ns, jobName), "Job " ~ jobName));
	}

	override void patchAgentStatus(string ns, string name, Json statusPatch)
	{
		const status = send(HTTPMethod.PATCH, crUrl(ns, "agents", name) ~ "/status", statusPatch,
			"application/merge-patch+json", [200, 404, 409]);
		// 404: the Agent was deleted after the event that led here; the watch drops it.
		if (status == 409)
		{
			// The patch carried a resourceVersion precondition and the Agent changed
			// since we read it: drop this stale write. The next watch/poll reconcile
			// recomputes from fresh state — optimistic concurrency, no lost update.
			logInfo("status patch conflict for %s: superseded, will reconcile again", name);
			return;
		}
		recordStatusPatch();
	}

	override void patchAgent(string ns, string name, Json patch)
	{
		// 422: a JSON-patch `test` op failed because the finalizer list changed since our
		// read; drop the write and let the next reconcile recompute it from fresh state.
		if (send(HTTPMethod.PATCH, crUrl(ns, "agents", name), patch, "application/json-patch+json", [200, 404, 422]) == 422)
			logInfo("finalizer patch conflict for %s: list changed, will reconcile again", name);
	}

	/// List every Agent in the namespace, following `continue` tokens across pages
	/// so a large namespace arrives in bounded chunks. Returns the accumulated
	/// items with the list's `resourceVersion` — the point the watch resumes from.
	/// Controller-only (it sits beside `watchAgents`), not on the KubeClient seam.
	AgentListPage listAllAgents(string ns)
	{
		AgentListPage all;
		string continueToken;
		do
		{
			auto url = crCollectionUrl(ns, "agents") ~ "?limit=" ~ listPageLimit.to!string;
			if (continueToken.length)
				url ~= "&continue=" ~ continueToken;
			auto page = parseAgentListPage(getJson(url, "agents"));
			all.items ~= page.items;
			all.resourceVersion = page.resourceVersion;
			continueToken = page.continueToken;
		}
		while (continueToken.length);
		return all;
	}

	override void deleteAgent(string ns, string name, string resourceVersion = "")
	{
		// Without a name the URL is the collection's, and the DELETE removes every Agent.
		enforce(name.length, "deleteAgent: an Agent name is required");
		// Background: the Agent goes now and its Job, owned by it, is collected after.
		auto body = Json([
			"apiVersion": Json("meta.k8s.io/v1"),
			"kind": Json("DeleteOptions"),
			"propagationPolicy": Json("Background"),
		]);
		if (resourceVersion.length)
			body["preconditions"] = Json(["resourceVersion": Json(resourceVersion)]);
		const contentType = "application/json";
		// 409: the Agent changed since our cache snapshot — skip the delete rather than
		// remove a newer object. 404: already gone. Both are non-errors for pruning.
		send(HTTPMethod.DELETE, crUrl(ns, "agents", name), body, contentType, [200, 202, 404, 409]);
	}

	override string podNameForJob(string ns, string jobName)
	{
		auto list = getJson(podsUrl(ns) ~ "?labelSelector=job-name=" ~ jobName, "pods for " ~ jobName);
		if (list.type == Json.Type.object)
			if (auto items = "items" in list)
				if (items.type == Json.Type.array && items.get!(Json[]).length)
					return items.get!(Json[])[0]["metadata"]["name"].get!string;
		return "";
	}

	/// The Agent `name`; throws `NotFound` when it does not exist. Controller-only: the
	/// prompt API reads it fresh to route a prompt to the run's pod.
	Agent getAgent(string ns, string name)
	{
		return parseAgent(getJson(crUrl(ns, "agents", name), "Agent " ~ name));
	}

	/// The pods of the Job `jobName`, as the API's list document.
	Json podsForJob(string ns, string jobName)
	{
		return getJson(podsUrl(ns) ~ "?labelSelector=job-name=" ~ jobName, "pods for " ~ jobName);
	}

	override PodResult podResult(string ns, string podName)
	{
		auto pod = getJson(podUrl(ns, podName), "pod " ~ podName);
		// The agent container never started on a pod that failed before it ran, and the log
		// endpoint answers 400 for it: that is an empty log, not an unreadable pod.
		const log = capOutput(getText(podLogUrl(ns, podName, agentContainerName), "logs for " ~ podName, true),
			config.maxOutputBytes);
		const courierLog = hasContainer(pod, courierContainerName)
			? getText(podLogUrl(ns, podName, courierContainerName), "courier logs for " ~ podName) : "";
		const end = podEnd(pod);
		return PodResult(agentExitCode(pod), log, courierLog, end.note, end.killReason, podInfrastructureFailure(pod));
	}

	override string secretValue(string ns, string name, string key)
	{
		return secretKeyValue(getJson(config.apiBase ~ "/api/v1/namespaces/" ~ ns ~ "/secrets/" ~ name,
			"Secret " ~ name), key);
	}

	override AgentDefinition[] listAgentDefinitions(string ns)
	{
		import std.algorithm.iteration : map;
		import std.array : array;

		return getJson(crCollectionUrl(ns, "agentdefinitions"), "agentdefinitions")["items"]
			.opt!(Json[])(null)
			.map!(item => parseAgentDefinition(item))
			.array;
	}

	/// Server-side apply the ModelCatalog, then its status: the status subresource ignores
	/// what an apply to the object carries, and an apply to `/status` needs the object to exist.
	override void applyModelCatalog(string ns, Json catalog)
	{
		const url = crUrl(ns, "modelcatalogs", modelCatalogName);
		send(HTTPMethod.PATCH, url ~ applyQuery, catalog, applyContentType, [200, 201]);
		send(HTTPMethod.PATCH, url ~ "/status" ~ applyQuery, catalog, applyContentType, [200, 201]);
	}

	override AgentSpawner[] listAgentSpawners(string ns)
	{
		import std.algorithm.iteration : map;
		import std.array : array;

		return getJson(crCollectionUrl(ns, "agentspawners"), "agentspawners")["items"]
			.opt!(Json[])(null)
			.map!(item => fromJson!AgentSpawner(item))
			.array;
	}

	override Agent[] listSpawnedAgents(string ns, const AgentSpawner spawner)
	{
		const selector = spawnerLabel ~ "=" ~ safeName(spawner.metadata.name);
		return parseAgentListPage(getJson(crCollectionUrl(ns, "agents") ~ "?labelSelector=" ~ selector,
			"agents of spawner " ~ spawner.metadata.name)).items;
	}

	override bool createAgent(string ns, Json agent)
	{
		return send(HTTPMethod.POST, crCollectionUrl(ns, "agents"), agent, "application/json", [201, 409]) == 201;
	}

	override AgentSpawner getAgentSpawner(string ns, string name)
	{
		return fromJson!AgentSpawner(getJson(crUrl(ns, "agentspawners", name), "AgentSpawner " ~ name));
	}

	override void patchAgentSpawnerStatus(string ns, string name, Json statusPatch)
	{
		send(HTTPMethod.PATCH, crUrl(ns, "agentspawners", name) ~ "/status", statusPatch,
			"application/merge-patch+json", [200]);
	}

	/// Stream Agent watch events (one newline-delimited JSON object per line) to
	/// `onLine` until the connection ends, resuming from `resourceVersion` (the
	/// last one observed; the controller seeds it from the list). A 410 Gone means
	/// that resourceVersion is too old to replay — surfaced as `WatchExpired` so
	/// the caller re-lists and resyncs rather than silently re-watching from a dead
	/// cursor. Any other non-200 (401 expired token, 403 RBAC regression, 5xx)
	/// throws: streaming its error body as "lines" would parse to zero events and
	/// look like a clean close, so the inform loop would reconnect every 2s forever
	/// with no log and no backoff while reconciliation silently degraded to the
	/// poll (#89). Throwing routes it to the loop's error path instead.
	void watchAgents(string ns, string resourceVersion, scope void delegate(string line) onLine)
	{
		const url = crCollectionUrl(ns, "agents") ~ watchQuery(resourceVersion, watchTimeoutSeconds);
		requestHTTP(url,
			(scope HTTPClientRequest req) { authorize(req); },
			(scope HTTPClientResponse res) {
				if (res.statusCode == 410)
				{
					res.dropBody();
					throw new WatchExpired("watch resourceVersion " ~ resourceVersion ~ " is too old (410 Gone)");
				}
				if (res.statusCode != 200)
				{
					res.dropBody();
					throw new Exception("watch agents: unexpected status " ~ res.statusCode.to!string);
				}
				// One reader for the whole body: vibe asserts on a `bodyReader` asked for
				// again once the body has ended, which is how a clean close looks.
				auto reader = res.bodyReader;
				while (!reader.empty)
				{
					auto line = cast(string) reader.readLine(maxWatchLineBytes, "\n");
					if (line.length)
						onLine(line);
				}
			}, watchSettings);
	}

	/// Read the leader-election Lease. A 404 means none has been created yet,
	/// reported as `exists = false` rather than thrown — that is the signal to
	/// create one.
	override LeaseRecord getLease(string ns, string name)
	{
		int status;
		auto document = requestJson(leaseUrl(ns, name), status);
		if (status == 404)
			return LeaseRecord.init;
		enforce(status == 200, "Lease " ~ name ~ ": unexpected status " ~ status.to!string);
		return parseLeaseRecord(document);
	}

	/// Create the Lease. Returns true when we created it (201); a 409 means another
	/// replica created it first, so we did not win leadership.
	override bool createLease(string ns, Json body)
	{
		return send(HTTPMethod.POST, leasesUrl(ns), body, "application/json", [201, 409]) == 201;
	}

	/// Merge-patch the Lease (renew or takeover). Returns true when the write landed
	/// (200); a 409 means our resourceVersion was stale — another replica wrote
	/// first — so we did not hold or take leadership this tick.
	override bool patchLease(string ns, string name, Json body)
	{
		return send(HTTPMethod.PATCH, leaseUrl(ns, name), body, "application/merge-patch+json",
			[200, 409]) == 200;
	}

	/// GET a JSON document, returning the HTTP `status` and (on 200) the parsed
	/// body. The 404 policy is the caller's: `getJson` throws `NotFound`, while a
	/// Lease read treats it as "absent".
	private Json requestJson(string url, out int status)
	{
		Json document;
		int observed;
		timedRequest("GET", url,
			(scope HTTPClientRequest req) { authorize(req); },
			(scope HTTPClientResponse res) {
				observed = res.statusCode;
				const body = res.bodyReader.readAllUTF8(false, maxResponseBytes);
				if (observed == 200)
					document = parseJsonString(body);
			});
		status = observed;
		return document;
	}

	private Json getJson(string url, string what)
	{
		int status;
		auto document = requestJson(url, status);
		enforce(status != 404, new NotFound(what ~ " not found"));
		enforce(status == 200, what ~ ": unexpected status " ~ status.to!string);
		return document;
	}

	private string getText(string url, string what, bool emptyOnBadRequest = false)
	{
		string body;
		int status;
		timedRequest("GET", url,
			(scope HTTPClientRequest req) { authorize(req); },
			(scope HTTPClientResponse res) {
				status = res.statusCode;
				body = res.bodyReader.readAllUTF8(false, maxResponseBytes);
			});
		if (emptyOnBadRequest && status == 400)
			return "";
		enforce(status == 200, what ~ ": unexpected status " ~ status.to!string);
		return body;
	}

	/// The `agent` container's terminated exit code from a pod object, or 0 when it
	/// is not present (pod still running, or already GC'd).
	private int agentExitCode(Json pod)
	{
		if (pod.type != Json.Type.object)
			return 0;
		auto status = "status" in pod;
		if (status is null || status.type != Json.Type.object)
			return 0;
		auto containers = "containerStatuses" in *status;
		if (containers is null || containers.type != Json.Type.array)
			return 0;
		foreach (container; containers.get!(Json[]))
		{
			if (container.type != Json.Type.object)
				continue;
			auto name = "name" in container;
			if (name is null || name.get!string != agentContainerName)
				continue;
			auto state = "state" in container;
			if (state is null || state.type != Json.Type.object)
				continue;
			auto terminated = "terminated" in *state;
			if (terminated is null || terminated.type != Json.Type.object)
				continue;
			auto code = "exitCode" in *terminated;
			if (code !is null && code.type == Json.Type.int_)
				return cast(int) code.get!long;
		}
		return 0;
	}

	private int send(HTTPMethod method, string url, Json body, string contentType, int[] okCodes)
	{
		int status;
		timedRequest(httpMethodString(method), url,
			(scope HTTPClientRequest req) {
				req.method = method;
				authorize(req);
				if (body.type != Json.Type.undefined && body.type != Json.Type.null_)
					req.writeBody(cast(const(ubyte)[]) body.toString(), contentType);
			},
			(scope HTTPClientResponse res) { status = res.statusCode; res.dropBody(); });
		enforce(okCodes.canFind(status), url ~ ": unexpected status " ~ status.to!string);
		return status;
	}

	/// Issue one short request and record its wall-clock duration against the API
	/// latency summary, labelled by `verb`. The long-lived `watchAgents` stream is
	/// deliberately not routed here — it is not a request/response RPC.
	private void timedRequest(string verb, string url,
		scope void delegate(scope HTTPClientRequest) onRequest,
		scope void delegate(scope HTTPClientResponse) onResponse)
	{
		const start = MonoTime.currTime;
		requestHTTP(url, onRequest, onResponse, settings);
		recordApiCall(verb, (MonoTime.currTime - start).total!"nsecs" / 1e9);
	}

	private void authorize(scope HTTPClientRequest req)
	{
		cachedToken = refreshToken(config.tokenPath, cachedToken);
		if (cachedToken.length)
			req.headers["Authorization"] = "Bearer " ~ cachedToken;
	}

	private string crUrl(string ns, string plural, string name)
	{
		return crCollectionUrl(ns, plural) ~ "/" ~ name;
	}

	private string crCollectionUrl(string ns, string plural)
	{
		return config.apiBase ~ "/apis/" ~ crGroup ~ "/" ~ crVersion ~ "/namespaces/" ~ ns ~ "/" ~ plural;
	}

	private string jobsUrl(string ns)
	{
		return config.apiBase ~ "/apis/batch/v1/namespaces/" ~ ns ~ "/jobs";
	}

	private string jobUrl(string ns, string name)
	{
		return jobsUrl(ns) ~ "/" ~ name;
	}

	private string podsUrl(string ns)
	{
		return config.apiBase ~ "/api/v1/namespaces/" ~ ns ~ "/pods";
	}

	private string podUrl(string ns, string name)
	{
		return podsUrl(ns) ~ "/" ~ name;
	}

	private string podLogUrl(string ns, string name, string container)
	{
		// Name the container explicitly: a Station template with a sidecar makes an
		// unqualified /log 400 ("a container name must be specified"), which would mark
		// every run in that Station output-unavailable.
		return podUrl(ns, name) ~ "/log?container=" ~ container ~ "&tailLines="
			~ logTailLines.to!string;
	}

	private string leasesUrl(string ns)
	{
		return config.apiBase ~ "/apis/coordination.k8s.io/v1/namespaces/" ~ ns ~ "/leases";
	}

	private string leaseUrl(string ns, string name)
	{
		return leasesUrl(ns) ~ "/" ~ name;
	}
}

/// Read the leadership fields out of a Lease object. Missing fields fall back to
/// their zero value — a freshly created Lease may not carry every field yet.
/// The base64-decoded `data[key]` of a Secret object; throws `NotFound` when it is absent.
string secretKeyValue(Json secret, string key)
{
	import std.base64 : Base64;

	const entries = secret["data"];
	const data = entries.type == Json.Type.object ? entries[key] : Json.undefined;
	enforce(data.type == Json.Type.string, new NotFound("Secret has no key " ~ key));
	return cast(string) Base64.decode(data.get!string);
}

LeaseRecord parseLeaseRecord(Json lease)
{
	LeaseRecord record;
	record.exists = true;
	record.resourceVersion = leaseField(lease, "metadata", "resourceVersion");
	record.holder = leaseField(lease, "spec", "holderIdentity");
	record.renewTime = leaseField(lease, "spec", "renewTime");
	record.transitions = cast(int) leaseTransitions(lease);
	return record;
}

/// The waiting reasons of a container that cannot start for lack of a precondition.
private immutable infrastructureWaitingReasons = ["ImagePullBackOff", "ErrImagePull", "InvalidImageName",
	"CreateContainerConfigError", "CreateContainerError"];

private Json[] listAt(Json object, string key)
{
	auto list = child(object, key);
	return list.type == Json.Type.array ? list.get!(Json[]) : null;
}

/// Whether the pod object `pod` failed for lack of a precondition rather than because the
/// agent ran and failed: evicted, a container OOM-killed, one waiting on an image or a
/// missing Secret, or an init container that failed before the agent started.
private bool podInfrastructureFailure(Json pod)
{
	auto podStatus = child(pod, "status");
	if (jsonString(podStatus, "reason") == "Evicted")
		return true;
	foreach (container; listAt(podStatus, "containerStatuses") ~ listAt(podStatus, "initContainerStatuses"))
	{
		auto state = child(container, "state");
		if (infrastructureWaitingReasons.canFind(jsonString(child(state, "waiting"), "reason"))
			|| jsonString(child(state, "terminated"), "reason") == "OOMKilled")
			return true;
	}
	return listAt(podStatus, "initContainerStatuses")
		.canFind!(container => child(child(child(container, "state"), "terminated"), "exitCode").opt!long(0) != 0);
}

unittest // an evicted, OOM-killed, unpullable or init-failed pod is infrastructure; an agent exit is not
{
	static bool infra(string json) => podInfrastructureFailure(parseJsonString(json));

	[
		infra(`{"status":{"reason":"Evicted"}}`),
		infra(`{"status":{"containerStatuses":[{"state":{"terminated":{"exitCode":137,"reason":"OOMKilled"}}}]}}`),
		infra(`{"status":{"containerStatuses":[{"state":{"waiting":{"reason":"ImagePullBackOff"}}}]}}`),
		infra(`{"status":{"initContainerStatuses":[{"state":{"terminated":{"exitCode":28,"reason":"Error"}}}]}}`),
		infra(`{"status":{"containerStatuses":[{"state":{"terminated":{"exitCode":42,"reason":"Error"}}}]}}`),
		infra(`{"status":{"containerStatuses":[{"state":{"running":{}}}],"initContainerStatuses":[{"state":{"terminated":{"exitCode":0}}}]}}`),
		infra(`{}`),
	].should.equal([true, true, true, true, false, false, false]);
}

unittest // ErrImagePull, InvalidImageName, CreateContainerConfigError, and CreateContainerError (including on init containers) are infrastructure failures
{
	static bool infra(string json) => podInfrastructureFailure(parseJsonString(json));

	[
		infra(`{"status":{"containerStatuses":[{"state":{"waiting":{"reason":"ErrImagePull"}}}]}}`),
		infra(`{"status":{"containerStatuses":[{"state":{"waiting":{"reason":"InvalidImageName"}}}]}}`),
		infra(`{"status":{"containerStatuses":[{"state":{"waiting":{"reason":"CreateContainerConfigError"}}}]}}`),
		infra(`{"status":{"initContainerStatuses":[{"state":{"waiting":{"reason":"CreateContainerError"}}}]}}`),
		infra(`{"status":{"containerStatuses":[{"state":{"waiting":{"reason":"PodInitializing"}}}]}}`),
	].should.equal([true, true, true, true, false]);
}

/// Whether the pod object `pod` declares a container named `name`.
private bool hasContainer(Json pod, string name)
{
	auto spec = "spec" in pod;
	return spec !is null && (*spec)["containers"].opt!(Json[])(null)
		.canFind!(container => container["name"].opt!string("") == name);
}

unittest // a pod declaring a courier has one and a pod without it, or without a spec, has none
{
	const courier = parseJsonString(`{"spec":{"containers":[{"name":"agent"},{"name":"courier"}]}}`);
	const plain = parseJsonString(`{"spec":{"containers":[{"name":"agent"}]}}`);

	[hasContainer(courier, "courier"), hasContainer(plain, "courier"), hasContainer(Json.emptyObject, "courier")]
		.should.equal([true, false, false]);
}

/// How the kubelet ended a pod, when the pod says so.
private struct PodEnd
{
	string killReason; /// `oom` or `evicted`: the `reason` label of `agent_runs_killed_without_usage_total`
	string note; /// what leads the Agent's failureReason: `OOMKilled (memory limit 2Gi)` or `Evicted: <message>`
}

/// An `Evicted` pod with its message, or an `agent` container killed as `OOMKilled` with
/// its memory limit; empty when the pod gives neither.
private PodEnd podEnd(Json pod)
{
	auto podStatus = child(pod, "status");
	if (jsonString(podStatus, "reason") == "Evicted")
		return PodEnd("evicted", "Evicted: " ~ jsonString(podStatus, "message"));
	auto containers = child(podStatus, "containerStatuses");
	if (containers.type != Json.Type.array)
		return PodEnd.init;
	foreach (container; containers.get!(Json[]).filter!(container => jsonString(container, "name") == agentContainerName))
	{
		if (jsonString(child(child(container, "state"), "terminated"), "reason") != "OOMKilled")
			continue;
		const limit = agentMemoryLimit(pod);
		return PodEnd("oom", limit.length ? "OOMKilled (memory limit " ~ limit ~ ")" : "OOMKilled");
	}
	return PodEnd.init;
}

private string agentMemoryLimit(Json pod)
{
	auto containers = child(child(pod, "spec"), "containers");
	if (containers.type != Json.Type.array)
		return "";
	foreach (container; containers.get!(Json[]).filter!(container => jsonString(container, "name") == agentContainerName))
		return jsonString(child(child(container, "resources"), "limits"), "memory");
	return "";
}

private Json child(Json object, string key)
{
	if (object.type != Json.Type.object)
		return Json.undefined;
	auto value = key in object;
	return value is null ? Json.undefined : *value;
}

private string jsonString(Json object, string key)
{
	const value = child(object, key);
	return value.type == Json.Type.string ? value.get!string : "";
}

unittest // an OOMKilled agent container reads as oom with its limit, an Evicted pod as evicted with its message, a plain failure as neither
{
	const oom = parseJsonString(`{"spec":{"containers":[{"name":"agent","resources":{"limits":{"memory":"2Gi"}}}]},`
		~ `"status":{"containerStatuses":[{"name":"agent","state":{"terminated":{"exitCode":137,"reason":"OOMKilled"}}}]}}`);
	const evicted = parseJsonString(`{"status":{"phase":"Failed","reason":"Evicted","message":"low on memory"}}`);
	const plain = parseJsonString(`{"status":{"containerStatuses":[{"name":"agent","state":{"terminated":{"exitCode":1,"reason":"Error"}}}]}}`);

	[podEnd(oom), podEnd(evicted), podEnd(plain), podEnd(Json("not a pod"))].should.equal([
		PodEnd("oom", "OOMKilled (memory limit 2Gi)"), PodEnd("evicted", "Evicted: low on memory"), PodEnd.init, PodEnd.init]);
}

private string leaseField(Json lease, string section, string key)
{
	auto value = leaseSection(lease, section, key);
	return (value !is null && value.type == Json.Type.string) ? value.get!string : "";
}

private long leaseTransitions(Json lease)
{
	auto value = leaseSection(lease, "spec", "leaseTransitions");
	return (value !is null && value.type == Json.Type.int_) ? value.get!long : 0;
}

private Json* leaseSection(Json lease, string section, string key)
{
	if (lease.type != Json.Type.object)
		return null;
	auto sec = section in lease;
	if (sec is null || sec.type != Json.Type.object)
		return null;
	return key in *sec;
}

/// Server-side watch timeout: the API server closes the long poll after this many
/// seconds, forcing the inform loop to reconnect (and resume from its last
/// resourceVersion). Without it a silently dropped connection leaves the watch fiber
/// blocked on a dead socket until OS TCP keepalive fires (hours).
enum watchTimeoutSeconds = 300;

/// Client timeouts. Normal requests fail fast if the API server stalls; the watch is
/// a long poll, so its read timeout sits above the server-side close (a real idle
/// watch stays open) but still breaks a half-open connection that never sends FIN.
enum apiConnectTimeout = 10.seconds;
enum apiReadTimeout = 30.seconds;
enum watchReadTimeout = (watchTimeoutSeconds + 60).seconds;

/// The watch query string: stream changes since `resourceVersion`, asking the server
/// to end the long poll after `timeoutSeconds`. Free + pure so it is unit-testable.
private string watchQuery(string resourceVersion, int timeoutSeconds)
{
	return "?watch=1&allowWatchBookmarks=true&resourceVersion=" ~ resourceVersion ~ "&timeoutSeconds=" ~ timeoutSeconds.to!string;
}

/// The current bearer token, re-read from `path` so a rotated projected
/// service-account token is picked up — the kubelet swaps the file in place and the
/// token expires within ~1h, so a token read once at startup eventually 401s every
/// request. Falls back to `fallback` (the last good value) when no path is set
/// (out-of-cluster) or the file can't be read this instant (e.g. mid-rotation), so a
/// transient read never drops auth.
private string refreshToken(string path, string fallback)
{
	if (path.length == 0)
		return fallback;
	try
		return readText(path).strip;
	catch (Exception)
		return fallback;
}

version (unittest) import fluent.asserts;

unittest
{
	// URL construction is pure and worth pinning; building the client opens no
	// connection.
	auto client = new HttpKubeClient(ClusterConfig("https://api:443", "tok", "/ca", "ai-agents"));
	client.crUrl("ai-agents", "agents", "run-1").should.equal(
		"https://api:443/apis/agents.re-cinq.com/v1beta1/namespaces/ai-agents/agents/run-1");
	client.crCollectionUrl("ai-agents", "stations").should.equal(
		"https://api:443/apis/agents.re-cinq.com/v1beta1/namespaces/ai-agents/stations");
	client.jobUrl("ai-agents", "agent-job-run-1").should.equal(
		"https://api:443/apis/batch/v1/namespaces/ai-agents/jobs/agent-job-run-1");
	client.podLogUrl("ai-agents", "p1", "agent").should.equal(
		"https://api:443/api/v1/namespaces/ai-agents/pods/p1/log?container=agent&tailLines=10000");
	client.leaseUrl("ai-agents", "agent-controller").should.equal(
		"https://api:443/apis/coordination.k8s.io/v1/namespaces/ai-agents/leases/agent-controller");
}

unittest
{
	// The watch asks the server to close the long poll after timeoutSeconds, so a
	// silently dropped (half-open) connection can't wedge the watch indefinitely.
	watchQuery("12345", 300).should.equal("?watch=1&allowWatchBookmarks=true&resourceVersion=12345&timeoutSeconds=300");
}

unittest
{
	// Every request carries connect + read timeouts so a stalled API server can't
	// wedge a reconcile fiber (and starve Lease renewal) forever. The watch gets a
	// read timeout longer than its server-side long poll, so it survives idle periods
	// but a half-open (silently dropped) connection still breaks instead of blocking
	// for hours.
	auto client = new HttpKubeClient(ClusterConfig("https://api:443", "tok", "", "/ca", "ai-agents"));
	client.settings.connectTimeout.should.equal(apiConnectTimeout);
	client.settings.readTimeout.should.equal(apiReadTimeout);
	(client.watchSettings.readTimeout > client.settings.readTimeout).should.equal(true);
}

unittest
{
	import std.file : write, remove, tempDir;
	import std.path : buildPath;

	// No path configured (out-of-cluster) -> keep the static fallback token.
	refreshToken("", "static-tok").should.equal("static-tok");

	// A rotated token file is re-read; a trailing newline is stripped.
	const path = buildPath(tempDir, "ai-agent-token-test");
	write(path, "rotated-tok\n");
	scope (exit)
		remove(path);
	refreshToken(path, "old-tok").should.equal("rotated-tok");

	// An unreadable path falls back to the last good token (never drops auth).
	refreshToken("/no/such/token/file", "old-tok").should.equal("old-tok");
}

unittest
{
	auto record = parseLeaseRecord(parseJsonString(`{"metadata":{"resourceVersion":"99"},
		"spec":{"holderIdentity":"pod-a","renewTime":"2026-06-23T00:00:00.000000Z","leaseTransitions":3}}`));
	record.should.equal(LeaseRecord(true, "pod-a", "2026-06-23T00:00:00.000000Z", "99", 3));

	// A Lease that has not been created yet leaves exists false and fields empty.
	LeaseRecord.init.should.equal(LeaseRecord(false, "", "", "", 0));
}

unittest // Secret with base64 data anthropic-key decodes to sk-ant-test
{
	secretKeyValue(parseJsonString(`{"kind":"Secret","metadata":{"name":"agent-secrets"},
		"data":{"anthropic-key":"c2stYW50LXRlc3Q="}}`), "anthropic-key").should.equal("sk-ant-test");
}

unittest // Secret without the key, or without data, throws NotFound naming the key
{
	secretKeyValue(parseJsonString(`{"data":{"other":"eA=="}}`), "anthropic-key").should
		.throwException!NotFound.withMessage("Secret has no key anthropic-key");
	secretKeyValue(parseJsonString(`{"metadata":{}}`), "anthropic-key").should
		.throwException!NotFound.withMessage("Secret has no key anthropic-key");
}

unittest // patchAgent sends the finalizer patch as application/json-patch+json to the Agent's URL
{
	import vibe.http.server : HTTPServerRequest, HTTPServerResponse, HTTPServerSettings, listenHTTP;
	import vibe.stream.operations : readAllUTF8;

	string received;
	auto settings = new HTTPServerSettings;
	settings.port = 0;
	settings.bindAddresses = ["127.0.0.1"];
	auto listener = listenHTTP(settings, (scope HTTPServerRequest req, scope HTTPServerResponse res) {
		received = req.method.httpMethodString ~ " " ~ req.requestURI ~ " " ~ req.contentType ~ " "
			~ req.bodyReader.readAllUTF8;
		res.writeBody("{}", "application/json");
	});
	scope (exit)
		listener.stopListening();
	const apiBase = "http://127.0.0.1:" ~ listener.bindAddresses[0].port.to!string;
	auto client = new HttpKubeClient(ClusterConfig(apiBase, "tok", "", "", "ai-agents"));

	client.patchAgent("ai-agents", "run-1", parseJsonString(`[{"op":"remove","path":"/metadata/finalizers/0"}]`));

	received.should.equal("PATCH /apis/agents.re-cinq.com/v1beta1/namespaces/ai-agents/agents/run-1 "
		~ `application/json-patch+json [{"op":"remove","path":"/metadata/finalizers/0"}]`);
}

unittest // createPodDisruptionBudget POSTs to the policy/v1 path, takes 409 as already created, and throws on 403
{
	import std.exception : collectExceptionMsg;
	import vibe.http.server : HTTPServerRequest, HTTPServerResponse, HTTPServerSettings, listenHTTP;
	import vibe.stream.operations : readAllUTF8;

	string[] received;
	int status = 409;
	auto settings = new HTTPServerSettings;
	settings.port = 0;
	settings.bindAddresses = ["127.0.0.1"];
	auto listener = listenHTTP(settings, (scope HTTPServerRequest req, scope HTTPServerResponse res) {
		received ~= req.method.httpMethodString ~ " " ~ req.requestURI ~ " " ~ req.bodyReader.readAllUTF8;
		res.statusCode = status;
		res.writeBody("{}", "application/json");
	});
	scope (exit)
		listener.stopListening();
	const apiBase = "http://127.0.0.1:" ~ listener.bindAddresses[0].port.to!string;
	auto client = new HttpKubeClient(ClusterConfig(apiBase, "tok", "", "", "ai-agents"));
	const budget = parseJsonString(`{"kind":"PodDisruptionBudget"}`);

	client.createPodDisruptionBudget("ai-agents", budget);
	status = 403;
	const forbidden = collectExceptionMsg(client.createPodDisruptionBudget("ai-agents", budget));

	received.should.equal([
		`POST /apis/policy/v1/namespaces/ai-agents/poddisruptionbudgets {"kind":"PodDisruptionBudget"}`,
		`POST /apis/policy/v1/namespaces/ai-agents/poddisruptionbudgets {"kind":"PodDisruptionBudget"}`]);
	forbidden.should.equal(apiBase ~ "/apis/policy/v1/namespaces/ai-agents/poddisruptionbudgets: unexpected status 403");
}

unittest // applyModelCatalog server-side applies the default ModelCatalog, then its status
{
	import vibe.http.server : HTTPServerRequest, HTTPServerResponse, HTTPServerSettings, listenHTTP;
	import vibe.stream.operations : readAllUTF8;

	string[] received;
	auto settings = new HTTPServerSettings;
	settings.port = 0;
	settings.bindAddresses = ["127.0.0.1"];
	auto listener = listenHTTP(settings, (scope HTTPServerRequest req, scope HTTPServerResponse res) {
		received ~= req.method.httpMethodString ~ " " ~ req.requestURI ~ " " ~ req.contentType ~ " "
			~ req.bodyReader.readAllUTF8;
		res.writeBody("{}", "application/json");
	});
	scope (exit)
		listener.stopListening();
	const apiBase = "http://127.0.0.1:" ~ listener.bindAddresses[0].port.to!string;
	auto client = new HttpKubeClient(ClusterConfig(apiBase, "tok", "", "", "ai-agents"));

	client.applyModelCatalog("ai-agents", parseJsonString(`{"kind":"ModelCatalog"}`));

	const url = "/apis/agents.re-cinq.com/v1beta1/namespaces/ai-agents/modelcatalogs/default";
	received.should.equal([
		"PATCH " ~ url ~ `?fieldManager=ai-agent-controller&force=true application/apply-patch+yaml {"kind":"ModelCatalog"}`,
		"PATCH " ~ url ~ `/status?fieldManager=ai-agent-controller&force=true application/apply-patch+yaml {"kind":"ModelCatalog"}`
	]);
}

unittest // listAgentDefinitions reads the namespace's AgentDefinitions review and triage
{
	import std.algorithm.iteration : map;
	import std.array : array;
	import vibe.http.server : HTTPServerRequest, HTTPServerResponse, HTTPServerSettings, listenHTTP;

	string requested;
	auto settings = new HTTPServerSettings;
	settings.port = 0;
	settings.bindAddresses = ["127.0.0.1"];
	auto listener = listenHTTP(settings, (scope HTTPServerRequest req, scope HTTPServerResponse res) {
		requested = req.requestURI;
		res.writeBody(`{"kind":"AgentDefinitionList","items":[{"metadata":{"name":"review"},"spec":{"prompt":"p"}},
			{"metadata":{"name":"triage"},"spec":{"prompt":"p"}}]}`, "application/json");
	});
	scope (exit)
		listener.stopListening();
	const apiBase = "http://127.0.0.1:" ~ listener.bindAddresses[0].port.to!string;
	auto client = new HttpKubeClient(ClusterConfig(apiBase, "tok", "", "", "ai-agents"));

	client.listAgentDefinitions("ai-agents").map!(definition => definition.metadata.name).array
		.should.equal(["review", "triage"]);
	requested.should.equal("/apis/agents.re-cinq.com/v1beta1/namespaces/ai-agents/agentdefinitions");
}

unittest // the spawner client lists spawners and their Agents, gets a spawner, creates an Agent and patches status
{
	import std.algorithm.iteration : map;
	import std.array : array;
	import vibe.http.server : HTTPServerRequest, HTTPServerResponse, HTTPServerSettings, listenHTTP;
	import vibe.stream.operations : readAllUTF8;

	string[] received;
	auto settings = new HTTPServerSettings;
	settings.port = 0;
	settings.bindAddresses = ["127.0.0.1"];
	auto listener = listenHTTP(settings, (scope HTTPServerRequest req, scope HTTPServerResponse res) {
		received ~= req.method.httpMethodString ~ " " ~ req.requestURI ~ " " ~ req.contentType ~ " "
			~ req.bodyReader.readAllUTF8;
		if (req.method == HTTPMethod.POST)
			res.statusCode = 201;
		res.writeBody(`{"items":[{"metadata":{"name":"nightly"},"spec":{"schedule":"0 3 * * *"}}]}`, "application/json");
	});
	scope (exit)
		listener.stopListening();
	const apiBase = "http://127.0.0.1:" ~ listener.bindAddresses[0].port.to!string;
	auto client = new HttpKubeClient(ClusterConfig(apiBase, "tok", "", "", "ai-agents"));

	auto spawners = client.listAgentSpawners("ai-agents");
	spawners.map!(spawner => spawner.spec.schedule).array.should.equal(["0 3 * * *"]);
	client.listSpawnedAgents("ai-agents", spawners[0]);
	client.getAgentSpawner("ai-agents", "nightly");
	client.createAgent("ai-agents", parseJsonString(`{"kind":"Agent"}`)).should.equal(true);
	client.patchAgentSpawnerStatus("ai-agents", "nightly", parseJsonString(`{"status":{"lastAgent":"a"}}`));

	const base = "/apis/agents.re-cinq.com/v1beta1/namespaces/ai-agents/";
	received.should.equal([
		"GET " ~ base ~ "agentspawners  ",
		"GET " ~ base ~ "agents?labelSelector=agents.re-cinq.com/spawner=nightly  ",
		"GET " ~ base ~ "agentspawners/nightly  ",
		"POST " ~ base ~ `agents application/json {"kind":"Agent"}`,
		"PATCH " ~ base ~ `agentspawners/nightly/status application/merge-patch+json {"status":{"lastAgent":"a"}}`
	]);
}

unittest // #118: a status patch for an Agent deleted since the event is dropped, not thrown
{
	import vibe.http.server : HTTPServerRequest, HTTPServerResponse, HTTPServerSettings, listenHTTP;
	import vibe.http.status : HTTPStatus;

	auto settings = new HTTPServerSettings;
	settings.port = 0;
	settings.bindAddresses = ["127.0.0.1"];
	auto listener = listenHTTP(settings, (scope HTTPServerRequest req, scope HTTPServerResponse res) {
		res.writeBody(`{"kind":"Status","code":404}`, HTTPStatus.notFound, "application/json");
	});
	scope (exit)
		listener.stopListening();
	const apiBase = "http://127.0.0.1:" ~ listener.bindAddresses[0].port.to!string;
	auto client = new HttpKubeClient(ClusterConfig(apiBase, "tok", "", "", "ai-agents"));

	client.patchAgentStatus("ai-agents", "gone", parseJsonString(`{"status":{"phase":"Running"}}`));
}

unittest // #118: with no CA bundle there is no TLS setup to fail silently
{
	(HttpKubeClient.makeSettings("", 1.seconds).tlsContextSetup is null).should.equal(true);
}

unittest // #70: deleteAgent with no name refuses, since a DELETE on the collection URL removes every Agent
{
	import std.exception : assertThrown;
	import vibe.http.server : HTTPServerRequest, HTTPServerResponse, HTTPServerSettings, listenHTTP;

	int requests;
	auto settings = new HTTPServerSettings;
	settings.port = 0;
	settings.bindAddresses = ["127.0.0.1"];
	auto listener = listenHTTP(settings, (scope HTTPServerRequest req, scope HTTPServerResponse res) {
		requests++;
		res.writeBody("{}", "application/json");
	});
	scope (exit)
		listener.stopListening();
	const apiBase = "http://127.0.0.1:" ~ listener.bindAddresses[0].port.to!string;
	auto client = new HttpKubeClient(ClusterConfig(apiBase, "tok", "", "", "ai-agents"));

	assertThrown(client.deleteAgent("ai-agents", "", "rv-1"));
	requests.should.equal(0);
}

unittest // #70: a preempting delete cascades to the run's Job in the background, precondition or not
{
	import vibe.http.server : HTTPServerRequest, HTTPServerResponse, HTTPServerSettings, listenHTTP;
	import vibe.stream.operations : readAllUTF8;

	string[] bodies;
	auto settings = new HTTPServerSettings;
	settings.port = 0;
	settings.bindAddresses = ["127.0.0.1"];
	auto listener = listenHTTP(settings, (scope HTTPServerRequest req, scope HTTPServerResponse res) {
		bodies ~= req.bodyReader.readAllUTF8;
		res.writeBody("{}", "application/json");
	});
	scope (exit)
		listener.stopListening();
	const apiBase = "http://127.0.0.1:" ~ listener.bindAddresses[0].port.to!string;
	auto client = new HttpKubeClient(ClusterConfig(apiBase, "tok", "", "", "ai-agents"));

	client.deleteAgent("ai-agents", "run-old", "rv-1");
	client.deleteAgent("ai-agents", "run-older");

	bodies.length.should.equal(2);
	parseJsonString(bodies[0]).should.equal(parseJsonString(`{"apiVersion":"meta.k8s.io/v1","kind":"DeleteOptions",`
		~ `"propagationPolicy":"Background","preconditions":{"resourceVersion":"rv-1"}}`));
	parseJsonString(bodies[1]).should.equal(parseJsonString(`{"apiVersion":"meta.k8s.io/v1","kind":"DeleteOptions",`
		~ `"propagationPolicy":"Background"}`));
}

unittest // podResult takes only a 400 on the agent log as an empty log; a 403 or 500 there still throws
{
	import std.exception : collectExceptionMsg;
	import vibe.http.server : HTTPServerRequest, HTTPServerResponse, HTTPServerSettings, listenHTTP;

	int logStatus = 403;
	auto settings = new HTTPServerSettings;
	settings.port = 0;
	settings.bindAddresses = ["127.0.0.1"];
	auto listener = listenHTTP(settings, (scope HTTPServerRequest req, scope HTTPServerResponse res) {
		if (req.requestURI.canFind("/log"))
		{
			res.statusCode = logStatus;
			res.writeBody(`{"kind":"Status"}`, "application/json");
			return;
		}
		res.writeBody(`{"metadata":{"name":"p1"},"status":{"phase":"Failed"}}`, "application/json");
	});
	scope (exit)
		listener.stopListening();
	const apiBase = "http://127.0.0.1:" ~ listener.bindAddresses[0].port.to!string;
	auto client = new HttpKubeClient(ClusterConfig(apiBase, "tok", "", "", "ai-agents"));

	const forbidden = collectExceptionMsg(client.podResult("ai-agents", "p1"));
	logStatus = 500;
	const serverError = collectExceptionMsg(client.podResult("ai-agents", "p1"));

	forbidden.should.equal("logs for p1: unexpected status 403");
	serverError.should.equal("logs for p1: unexpected status 500");
}

unittest // a watch after an ordinary request outlives an idle spell of 4 ordinary read timeouts and ends without an error when the server closes it
{
	import core.time : msecs;
	import vibe.core.core : sleep;
	import vibe.http.server : HTTPServerRequest, HTTPServerResponse, HTTPServerSettings, listenHTTP;

	const watchLine = `{"type":"ADDED"}`;
	auto settings = new HTTPServerSettings;
	settings.port = 0;
	settings.bindAddresses = ["127.0.0.1"];
	auto listener = listenHTTP(settings, (scope HTTPServerRequest req, scope HTTPServerResponse res) {
		if (!req.requestURI.canFind("watch=1"))
		{
			res.writeBody(`{"metadata":{"resourceVersion":"1"},"items":[]}`, "application/json");
			return;
		}
		res.bodyWriter.flush();
		sleep(400.msecs);
		res.bodyWriter.write(watchLine ~ "\n");
	});
	scope (exit)
		listener.stopListening();
	const apiBase = "http://127.0.0.1:" ~ listener.bindAddresses[0].port.to!string;
	auto client = new HttpKubeClient(ClusterConfig(apiBase, "tok", "", "", "ai-agents"));
	client.settings.readTimeout = 100.msecs;
	string[] lines;

	client.listAllAgents("ai-agents");
	client.watchAgents("ai-agents", "1", (string line) { lines ~= line; });

	lines.should.equal([watchLine]);
}
