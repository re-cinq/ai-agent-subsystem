module controller_run_failures_acceptance_test;

version (unittest)
{
	import std.algorithm.searching : canFind, startsWith;
	import std.array : split;
	import std.conv : to;
	import std.socket : AddressFamily, InternetAddress, TcpSocket;
	import std.string : indexOf, splitLines, strip;

	import fluent.asserts;
	import vibe.data.json : Json, parseJsonString;
	import vibe.http.client : HTTPClientRequest, HTTPClientResponse, requestHTTP;
	import vibe.http.common : HTTPMethod;
	import vibe.http.server : HTTPListener, HTTPServerRequest, HTTPServerResponse, HTTPServerSettings, listenHTTP;
	import vibe.http.status : HTTPStatus;
	import vibe.stream.operations : readAllUTF8;

	import agentcore.core.types : Phase;
	import agentcore.crds.agent : Agent;
	import agentcore.kube.jobs : jobNameFor;
	import agentcore.kube.jobspec : labelAgentDefinition, labelStation;
	import agentcore.reconcile.reconcile_driver : reconcileAgent;

	import health : startHealthServer;
	import httpkube : HttpKubeClient;
	import incluster : ClusterConfig;
	import metrics : resetMetrics;
	import readiness : Readiness;
	import runmetrics : recordRunEffect;

	private enum ns = "ai-agents";
	private enum stationPrefix = "/apis/agents.re-cinq.com/v1beta1/namespaces/" ~ ns ~ "/stations/";
	private enum defPrefix = "/apis/agents.re-cinq.com/v1beta1/namespaces/" ~ ns ~ "/agentdefinitions/";
	private enum agentPrefix = "/apis/agents.re-cinq.com/v1beta1/namespaces/" ~ ns ~ "/agents/";
	private enum jobPrefix = "/apis/batch/v1/namespaces/" ~ ns ~ "/jobs/";
	private enum podsCollection = "/api/v1/namespaces/" ~ ns ~ "/pods";
	private enum podPrefix = podsCollection ~ "/";

	private ushort healthPort;

	private string scrapeMetrics()
	{
		if (healthPort == 0)
		{
			auto probe = new TcpSocket(AddressFamily.INET);
			probe.bind(new InternetAddress("127.0.0.1", 0));
			healthPort = (cast(InternetAddress) probe.localAddress).port;
			probe.close();
			startHealthServer(healthPort, new Readiness);
		}
		string body_;
		int status;
		requestHTTP("http://127.0.0.1:" ~ healthPort.to!string ~ "/metrics",
			(scope HTTPClientRequest req) {},
			(scope HTTPClientResponse res) {
				status = res.statusCode;
				body_ = res.bodyReader.readAllUTF8();
			});
		status.should.equal(200);
		return body_;
	}

	private final class FakeKubeApi
	{
		string[string] stations;
		string[string] definitions;
		string[string] jobs;
		string[string] podNameByJob;
		string[string] pods;
		string[string] agentLogs;
		Json[][string] statusPatches;
		HTTPListener listener;
		string apiBase;

		this()
		{
			stations["stn"] = `{"metadata":{"name":"stn"},"spec":{"agentDefRef":"def",`
				~ `"template":{"spec":{"containers":[{"name":"agent","image":"node:22"}]}}}}`;
			definitions["def"] = `{"metadata":{"name":"def"},"spec":{"model":"claude-sonnet-4-6","prompt":"go"}}`;

			auto settings = new HTTPServerSettings;
			settings.port = 0;
			settings.bindAddresses = ["127.0.0.1"];
			listener = listenHTTP(settings, (scope HTTPServerRequest req, scope HTTPServerResponse res) {
				handle(req, res);
			});
			apiBase = "http://127.0.0.1:" ~ listener.bindAddresses[0].port.to!string;
		}

		void close()
		{
			listener.stopListening();
		}

		HttpKubeClient client()
		{
			return new HttpKubeClient(ClusterConfig(apiBase, "tok", "", "", ns));
		}

		private void handle(scope HTTPServerRequest req, scope HTTPServerResponse res)
		{
			const path = req.requestPath.toString();
			if (req.method == HTTPMethod.GET && path.startsWith(stationPrefix))
				return respondMap(res, stations, path[stationPrefix.length .. $]);
			if (req.method == HTTPMethod.GET && path.startsWith(defPrefix))
				return respondMap(res, definitions, path[defPrefix.length .. $]);
			if (req.method == HTTPMethod.GET && path.startsWith(jobPrefix))
				return respondMap(res, jobs, path[jobPrefix.length .. $]);
			if (req.method == HTTPMethod.GET && path == podsCollection)
			{
				const prefix = podsCollection ~ "?labelSelector=job-name=";
				const uri = req.requestURI;
				const jobName = uri.startsWith(prefix) ? uri[prefix.length .. $] : "";
				if (auto podName = jobName in podNameByJob)
				{
					res.writeBody(`{"items":[{"metadata":{"name":"` ~ *podName ~ `"}}]}`, "application/json");
					return;
				}
				res.writeBody(`{"items":[]}`, "application/json");
				return;
			}
			if (req.method == HTTPMethod.GET && path.startsWith(podPrefix))
			{
				const rest = path[podPrefix.length .. $];
				if (rest.canFind("/log"))
				{
					const podName = rest[0 .. rest.indexOf("/log")];
					if (auto logText = podName in agentLogs)
					{
						res.writeBody(*logText, "text/plain");
						return;
					}
					res.writeBody(`{"kind":"Status","code":400,"message":"container \"agent\" in pod \"`
							~ podName ~ `\" has not started"}`,
						HTTPStatus.badRequest, "application/json");
					return;
				}
				return respondMap(res, pods, rest);
			}
			if (req.method == HTTPMethod.PATCH && path.startsWith(agentPrefix))
			{
				const rest = path[agentPrefix.length .. $];
				if (rest.canFind("/status"))
				{
					const agentName = rest[0 .. rest.indexOf("/status")];
					statusPatches[agentName] ~= parseJsonString(req.bodyReader.readAllUTF8());
					res.writeBody("{}", "application/json");
					return;
				}
			}
			res.writeBody(`{"kind":"Status","code":404}`, HTTPStatus.notFound, "application/json");
		}

		private void respondMap(scope HTTPServerResponse res, string[string] entries, string key)
		{
			if (auto found = key in entries)
			{
				res.writeBody(*found, "application/json");
				return;
			}
			res.writeBody(`{"kind":"Status","code":404}`, HTTPStatus.notFound, "application/json");
		}
	}

	private Agent pendingAgent(string name, string stationRef)
	{
		Agent agent;
		agent.metadata.name = name;
		agent.metadata.resourceVersion = "1";
		agent.metadata.creationTimestamp = "2026-10-09T10:00:00Z";
		agent.metadata.labels = [labelStation: stationRef, labelAgentDefinition: "def"];
		agent.spec.stationRef = stationRef;
		agent.status.phase = Phase.pending;
		return agent;
	}

	private Agent runningAgent(string name, string stationRef = "stn")
	{
		Agent agent;
		agent.metadata.name = name;
		agent.metadata.resourceVersion = "1";
		agent.metadata.creationTimestamp = "2026-10-09T09:59:50Z";
		agent.metadata.labels = [labelStation: stationRef, labelAgentDefinition: "def"];
		agent.spec.stationRef = stationRef;
		agent.status.phase = Phase.running;
		agent.status.jobName = jobNameFor(name);
		agent.status.startedAt = "2026-10-09T10:00:00Z";
		return agent;
	}

	private void seedPodRun(FakeKubeApi api, string agentName, string jobJson, string podJson,
		bool includeAgentLog = false, string agentLog = "")
	{
		const jobName = jobNameFor(agentName);
		const podName = jobName ~ "-pod";
		api.jobs[jobName] = jobJson;
		api.podNameByJob[jobName] = podName;
		api.pods[podName] = podJson;
		if (includeAgentLog)
			api.agentLogs[podName] = agentLog;
	}

	private void reconcileAndRecord(HttpKubeClient client, Agent agent, string now = "2026-10-09T10:05:00Z")
	{
		const effect = reconcileAgent(client, ns, agent, "img", now, null);
		recordRunEffect(agent, effect, now);
	}

	private double failureCountForReason(string metricsText, string reason)
	{
		double total = 0;
		const prefix = "controller_run_failures_total{";
		foreach (rawLine; metricsText.splitLines())
		{
			const line = rawLine.strip();
			if (line.length == 0 || line[0] == '#' || !line.startsWith(prefix))
				continue;
			const closeBrace = line.indexOf('}');
			if (closeBrace < 0)
				continue;
			const labels = line[prefix.length .. closeBrace].split(",");
			const value = line[closeBrace + 1 .. $].strip().to!double;
			foreach (label; labels)
			{
				const trimmed = label.strip();
				if (trimmed.startsWith(`reason="`) && trimmed[$ - 1] == '"')
				{
					const labelReason = trimmed[`reason="`.length .. $ - 1];
					["infrastructure", "timeout", "agent"].canFind(labelReason).should.equal(true);
					if (labelReason == reason)
						total += value;
				}
			}
		}
		return total;
	}

	unittest // missing precondition failure emits reason="infrastructure" on /metrics
	{
		resetMetrics();
		auto api = new FakeKubeApi;
		scope (exit)
			api.close();

		reconcileAndRecord(api.client(), pendingAgent("run-missing-station", "missing-stn"));

		api.statusPatches["run-missing-station"].length.should.equal(1);
		api.statusPatches["run-missing-station"][0]["status"]["phase"].get!string.should.equal("Failed");

		const metricsText = scrapeMetrics();
		metricsText.should.contain("# TYPE controller_run_failures_total counter");
		failureCountForReason(metricsText, "infrastructure").should.equal(1);
		failureCountForReason(metricsText, "timeout").should.equal(0);
		failureCountForReason(metricsText, "agent").should.equal(0);
	}

	unittest // pod and init infrastructure failures emit reason="infrastructure" on /metrics
	{
		resetMetrics();
		auto api = new FakeKubeApi;
		scope (exit)
			api.close();

		enum backoffFailedJob = `{"status":{"conditions":[{"type":"Failed","status":"True",`
			~ `"reason":"BackoffLimitExceeded","message":"Job has reached the specified backoff limit"}]}}`;

		// OOMKilled
		seedPodRun(api, "run-oom", backoffFailedJob,
			`{"metadata":{"name":"agent-job-run-oom-pod"},"spec":{"containers":[{"name":"agent"}]},`
			~ `"status":{"phase":"Failed","containerStatuses":[{"name":"agent",`
			~ `"state":{"terminated":{"exitCode":137,"reason":"OOMKilled"}}}]}}`,
			true, "out of memory");

		// ImagePullBackOff
		seedPodRun(api, "run-imgpull", backoffFailedJob,
			`{"metadata":{"name":"agent-job-run-imgpull-pod"},"spec":{"containers":[{"name":"agent"}]},`
			~ `"status":{"phase":"Pending","containerStatuses":[{"name":"agent",`
			~ `"state":{"waiting":{"reason":"ImagePullBackOff","message":"Back-off pulling image"}}}]}}`);

		// Eviction
		seedPodRun(api, "run-evicted", backoffFailedJob,
			`{"metadata":{"name":"agent-job-run-evicted-pod"},"spec":{"containers":[{"name":"agent"}]},`
			~ `"status":{"phase":"Failed","reason":"Evicted","message":"The node was low on resource: memory."}}`);

		// Missing credentials Secret (CreateContainerConfigError)
		seedPodRun(api, "run-creds", backoffFailedJob,
			`{"metadata":{"name":"agent-job-run-creds-pod"},"spec":{"containers":[{"name":"agent"}]},`
			~ `"status":{"phase":"Pending","containerStatuses":[{"name":"agent",`
			~ `"state":{"waiting":{"reason":"CreateContainerConfigError","message":"secret \"agent-secrets\" not found"}}}]}}`);

		// Init failure (egress/provisioning) before agent started
		seedPodRun(api, "run-init", backoffFailedJob,
			`{"metadata":{"name":"agent-job-run-init-pod"},"spec":{"containers":[{"name":"agent"}]},`
			~ `"status":{"phase":"Failed","initContainerStatuses":[{"name":"init",`
			~ `"state":{"terminated":{"exitCode":28,"reason":"Error"}}}],"containerStatuses":[{"name":"agent",`
			~ `"state":{"waiting":{"reason":"PodInitializing"}}}]}}`);

		auto client = api.client();
		foreach (name; ["run-oom", "run-imgpull", "run-evicted", "run-creds", "run-init"])
			reconcileAndRecord(client, runningAgent(name));

		const metricsText = scrapeMetrics();
		metricsText.should.contain("# TYPE controller_run_failures_total counter");
		failureCountForReason(metricsText, "infrastructure").should.equal(5);
		failureCountForReason(metricsText, "timeout").should.equal(0);
		failureCountForReason(metricsText, "agent").should.equal(0);
	}

	unittest // timeout failures emit reason="timeout" on /metrics
	{
		resetMetrics();
		auto api = new FakeKubeApi;
		scope (exit)
			api.close();

		// Job DeadlineExceeded
		seedPodRun(api, "run-job-deadline",
			`{"status":{"conditions":[{"type":"Failed","status":"True",`
			~ `"reason":"DeadlineExceeded","message":"Job was active longer than specified deadline"}]}}`,
			`{"metadata":{"name":"agent-job-run-job-deadline-pod"},"spec":{"containers":[{"name":"agent"}]},`
			~ `"status":{"phase":"Failed","containerStatuses":[{"name":"agent",`
			~ `"state":{"terminated":{"exitCode":1,"reason":"Error"}}}]}}`,
			true, "");

		// Supervisor deadline (exit code 124)
		seedPodRun(api, "run-supervisor-deadline",
			`{"status":{"conditions":[{"type":"Failed","status":"True",`
			~ `"reason":"BackoffLimitExceeded","message":"Job has reached the specified backoff limit"}]}}`,
			`{"metadata":{"name":"agent-job-run-supervisor-deadline-pod"},"spec":{"containers":[{"name":"agent"}]},`
			~ `"status":{"phase":"Failed","containerStatuses":[{"name":"agent",`
			~ `"state":{"terminated":{"exitCode":124,"reason":"Error"}}}]}}`,
			true, "");

		auto client = api.client();
		reconcileAndRecord(client, runningAgent("run-job-deadline"));
		reconcileAndRecord(client, runningAgent("run-supervisor-deadline"));

		const metricsText = scrapeMetrics();
		metricsText.should.contain("# TYPE controller_run_failures_total counter");
		failureCountForReason(metricsText, "timeout").should.equal(2);
		failureCountForReason(metricsText, "infrastructure").should.equal(0);
		failureCountForReason(metricsText, "agent").should.equal(0);
	}

	unittest // agent CLI failure emits reason="agent" and succeeded run records no failure on /metrics
	{
		resetMetrics();
		auto api = new FakeKubeApi;
		scope (exit)
			api.close();

		seedPodRun(api, "run-agent-fail",
			`{"status":{"conditions":[{"type":"Failed","status":"True",`
			~ `"reason":"BackoffLimitExceeded","message":"Job has reached the specified backoff limit"}]}}`,
			`{"metadata":{"name":"agent-job-run-agent-fail-pod"},"spec":{"containers":[{"name":"agent"}]},`
			~ `"status":{"phase":"Failed","containerStatuses":[{"name":"agent",`
			~ `"state":{"terminated":{"exitCode":42,"reason":"Error"}}}]}}`,
			true, "agent failed");

		seedPodRun(api, "run-succeeded",
			`{"status":{"conditions":[{"type":"Complete","status":"True"}]}}`,
			`{"metadata":{"name":"agent-job-run-succeeded-pod"},"spec":{"containers":[{"name":"agent"}]},`
			~ `"status":{"phase":"Succeeded","containerStatuses":[{"name":"agent",`
			~ `"state":{"terminated":{"exitCode":0,"reason":"Completed"}}}]}}`,
			true, "done");

		auto client = api.client();
		reconcileAndRecord(client, runningAgent("run-agent-fail"));
		reconcileAndRecord(client, runningAgent("run-succeeded"));

		const metricsText = scrapeMetrics();
		metricsText.should.contain("# TYPE controller_run_failures_total counter");
		failureCountForReason(metricsText, "agent").should.equal(1);
		failureCountForReason(metricsText, "infrastructure").should.equal(0);
		failureCountForReason(metricsText, "timeout").should.equal(0);
	}
}
