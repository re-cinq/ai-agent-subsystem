module killed_without_usage_acceptance_test;

version (unittest)
{
	import std.algorithm.searching : endsWith;
	import std.ascii : newline;
	import std.conv : to;

	import fluent.asserts;
	import vibe.http.common : HTTPMethod;
	import vibe.http.server : HTTPListener, HTTPServerRequest, HTTPServerResponse, HTTPServerSettings, listenHTTP;
	import vibe.stream.operations : readAllUTF8;

	import agentcore.core.types : Phase;
	import agentcore.crds.agent : Agent;
	import agentcore.kube.jobspec : labelAgentDefinition, labelStation;
	import agentcore.reconcile.reconcile_driver : reconcileAgent;

	import httpkube : HttpKubeClient;
	import incluster : ClusterConfig;
	import metrics : renderMetrics, resetMetrics;
	import runmetrics : recordRunEffect;

	private struct SeededRun
	{
		string agentName;
		string jobName;
		string podName;
		string jobJson;
		string podJson;
		string podLog;
	}

	private Agent runningAgent(string name, string jobName)
	{
		Agent agent;
		agent.metadata.name = name;
		agent.metadata.namespace = "ai-agents";
		agent.metadata.resourceVersion = "10";
		agent.metadata.creationTimestamp = "2026-10-16T10:00:00Z";
		agent.metadata.labels = [
			labelStation: "stn",
			labelAgentDefinition: "def",
		];
		agent.spec.stationRef = "stn";
		agent.status.phase = Phase.running;
		agent.status.jobName = jobName;
		agent.status.startedAt = "2026-10-16T10:00:05Z";
		return agent;
	}

	private Agent pendingAgent(string name)
	{
		Agent agent;
		agent.metadata.name = name;
		agent.metadata.namespace = "ai-agents";
		agent.metadata.uid = "uid-" ~ name;
		agent.metadata.resourceVersion = "20";
		agent.metadata.creationTimestamp = "2026-10-16T10:04:00Z";
		agent.metadata.labels = [
			labelStation: "stn",
			labelAgentDefinition: "def",
		];
		agent.spec.stationRef = "stn";
		agent.status.phase = Phase.pending;
		return agent;
	}

	private HTTPListener startFakeKubeApi(SeededRun[] runs, out string apiBase, string concurrencyPolicy = "Allow")
	{
		auto settings = new HTTPServerSettings;
		settings.port = 0;
		settings.bindAddresses = ["127.0.0.1"];
		auto listener = listenHTTP(settings, (scope HTTPServerRequest req, scope HTTPServerResponse res) {
			cast(void) req.bodyReader.readAllUTF8();
			const path = req.requestPath.toString();
			foreach (run; runs)
			{
				if (path == "/apis/batch/v1/namespaces/ai-agents/jobs/" ~ run.jobName)
				{
					res.writeBody(run.jobJson, "application/json");
					return;
				}
				if (path == "/api/v1/namespaces/ai-agents/pods/" ~ run.podName)
				{
					res.writeBody(run.podJson, "application/json");
					return;
				}
				if (path == "/api/v1/namespaces/ai-agents/pods/" ~ run.podName ~ "/log")
				{
					res.writeBody(run.podLog, "text/plain");
					return;
				}
			}
			if (path == "/api/v1/namespaces/ai-agents/pods")
			{
				const uri = req.requestURI;
				foreach (run; runs)
				{
					if (uri.endsWith("job-name=" ~ run.jobName))
					{
						res.writeBody(`{"items":[` ~ run.podJson ~ `]}`, "application/json");
						return;
					}
				}
				res.writeBody(`{"items":[]}`, "application/json");
				return;
			}
			if (path == "/apis/agents.re-cinq.com/v1beta1/namespaces/ai-agents/stations/stn")
			{
				res.writeBody(
					`{"metadata":{"name":"stn"},"spec":{"agentDefRef":"def","concurrencyPolicy":"` ~
					concurrencyPolicy ~ `","template":{"spec":{"containers":[{"name":"agent"}]}}}}`,
					"application/json");
				return;
			}
			if (path == "/apis/agents.re-cinq.com/v1beta1/namespaces/ai-agents/agentdefinitions/def")
			{
				res.writeBody(`{"metadata":{"name":"def"},"spec":{"model":"claude-sonnet-4-6","prompt":"go"}}`,
					"application/json");
				return;
			}
			if (req.method == HTTPMethod.POST)
				res.statusCode = 201;
			res.writeBody("{}", "application/json");
		});
		apiBase = "http://127.0.0.1:" ~ listener.bindAddresses[0].port.to!string;
		return listener;
	}

	private void reconcileSeeded(SeededRun[] runs)
	{
		string apiBase;
		auto listener = startFakeKubeApi(runs, apiBase);
		scope (exit)
			listener.stopListening();

		ClusterConfig config;
		config.apiBase = apiBase;
		config.token = "tok";
		config.namespace = "ai-agents";
		auto client = new HttpKubeClient(config);

		Agent[] agents;
		foreach (run; runs)
			agents ~= runningAgent(run.agentName, run.jobName);
		foreach (agent; agents)
		{
			const now = "2026-10-16T10:05:00Z";
			const effect = reconcileAgent(client, "ai-agents", agent, "img", now, agents);
			recordRunEffect(agent, effect, now);
		}
	}
}

unittest // OOM-killed run pod without a usage report increments agent_runs_killed_without_usage_total{reason="oom"} on /metrics
{
	resetMetrics();

	SeededRun oomRun = {
		agentName: "run-oom",
		jobName: "agent-job-run-oom",
		podName: "agent-job-run-oom-pod",
		jobJson: `{"status":{"failed":1,"conditions":[{"type":"Failed","status":"True",` ~
			`"reason":"BackoffLimitExceeded","message":"Job has reached the specified backoff limit"}]}}`,
		podJson: `{"metadata":{"name":"agent-job-run-oom-pod"},"spec":{"containers":[{"name":"agent"}]},` ~
			`"status":{"phase":"Failed","containerStatuses":[{"name":"agent",` ~
			`"state":{"terminated":{"exitCode":137,"reason":"OOMKilled"}}}]}}`,
		podLog: `{"source":{"agent":"run-oom","station":"stn","pod":"agent-job-run-oom-pod"},` ~
			`"event":{"type":"system","subtype":"init"}}` ~ newline,
	};

	reconcileSeeded([oomRun]);

	const text = renderMetrics();
	text.should.contain("# TYPE agent_runs_killed_without_usage_total counter");
	text.should.contain(`agent_runs_killed_without_usage_total{reason="oom"} 1`);
}

unittest // timed-out and evicted run pods without usage reports increment agent_runs_killed_without_usage_total by reason
{
	resetMetrics();

	SeededRun timeoutRun = {
		agentName: "run-timeout",
		jobName: "agent-job-run-timeout",
		podName: "agent-job-run-timeout-pod",
		jobJson: `{"status":{"failed":1,"conditions":[{"type":"Failed","status":"True",` ~
			`"reason":"DeadlineExceeded","message":"Job was active longer than specified deadline"}]}}`,
		podJson: `{"metadata":{"name":"agent-job-run-timeout-pod"},"spec":{"containers":[{"name":"agent"}]},` ~
			`"status":{"phase":"Failed","containerStatuses":[{"name":"agent",` ~
			`"state":{"terminated":{"exitCode":137,"reason":"Error"}}}]}}`,
		podLog: `{"source":{"agent":"run-timeout","station":"stn","pod":"agent-job-run-timeout-pod"},` ~
			`"event":{"type":"system","subtype":"init"}}` ~ newline,
	};
	SeededRun evictedRun = {
		agentName: "run-evicted",
		jobName: "agent-job-run-evicted",
		podName: "agent-job-run-evicted-pod",
		jobJson: `{"status":{"failed":1,"conditions":[{"type":"Failed","status":"True",` ~
			`"reason":"BackoffLimitExceeded","message":"Job has reached the specified backoff limit"}]}}`,
		podJson: `{"metadata":{"name":"agent-job-run-evicted-pod"},"spec":{"containers":[{"name":"agent"}]},` ~
			`"status":{"phase":"Failed","reason":"Evicted","message":"The node was low on resource: memory.",` ~
			`"containerStatuses":[{"name":"agent","state":{"terminated":{"exitCode":137}}}]}}`,
		podLog: "",
	};

	reconcileSeeded([timeoutRun, evictedRun]);

	const text = renderMetrics();
	text.should.contain(`agent_runs_killed_without_usage_total{reason="timeout"} 1`);
	text.should.contain(`agent_runs_killed_without_usage_total{reason="evicted"} 1`);
}

unittest // run pod that wrote its usage report before being killed does not increment agent_runs_killed_without_usage_total
{
	resetMetrics();

	SeededRun withUsage = {
		agentName: "run-with-usage",
		jobName: "agent-job-run-with-usage",
		podName: "agent-job-run-with-usage-pod",
		jobJson: `{"status":{"failed":1,"conditions":[{"type":"Failed","status":"True",` ~
			`"reason":"BackoffLimitExceeded","message":"Job has reached the specified backoff limit"}]}}`,
		podJson: `{"metadata":{"name":"agent-job-run-with-usage-pod"},"spec":{"containers":[{"name":"agent"}]},` ~
			`"status":{"phase":"Failed","containerStatuses":[{"name":"agent",` ~
			`"state":{"terminated":{"exitCode":137,"reason":"OOMKilled"}}}]}}`,
		podLog: `{"source":{"agent":"run-with-usage","station":"stn","pod":"agent-job-run-with-usage-pod"},` ~
			`"event":{"type":"system","subtype":"init"}}` ~ newline ~
			`{"source":{"agent":"run-with-usage","station":"stn","pod":"agent-job-run-with-usage-pod"},` ~
			`"event":{"type":"result","subtype":"success","is_error":false,"total_cost_usd":0.002,` ~
			`"usage":{"input_tokens":10,"output_tokens":5}}}` ~ newline,
	};

	reconcileSeeded([withUsage]);

	renderMetrics().should.not.contain("agent_runs_killed_without_usage_total");
}

unittest // running run preempted under Replace increments agent_runs_killed_without_usage_total{reason="cancelled"} on /metrics
{
	resetMetrics();

	string apiBase;
	auto listener = startFakeKubeApi([], apiBase, "Replace");
	scope (exit)
		listener.stopListening();

	ClusterConfig config;
	config.apiBase = apiBase;
	config.token = "tok";
	config.namespace = "ai-agents";
	auto client = new HttpKubeClient(config);

	auto inFlight = runningAgent("run-in-flight", "agent-job-run-in-flight");
	auto replacement = pendingAgent("run-replacement");
	auto cached = [inFlight, replacement];
	const now = "2026-10-16T10:05:00Z";

	const effect = reconcileAgent(client, "ai-agents", replacement, "img", now, cached);
	recordRunEffect(replacement, effect, now);

	effect.preemptedAgent.should.equal("run-in-flight");
	const text = renderMetrics();
	text.should.contain("# TYPE agent_runs_killed_without_usage_total counter");
	text.should.contain(`agent_runs_killed_without_usage_total{reason="cancelled"} 1`);
}
