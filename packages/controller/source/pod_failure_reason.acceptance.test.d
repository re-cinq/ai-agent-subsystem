module pod_failure_reason_acceptance_test;

version (unittest)
{
	import std.conv : to;
	import fluent.asserts;
	import vibe.data.json : Json, parseJsonString;
	import vibe.http.common : HTTPMethod;
	import vibe.http.server : HTTPServerRequest, HTTPServerResponse, HTTPServerSettings, listenHTTP;
	import vibe.stream.operations : readAllUTF8;

	import agentcore.core.types : Phase;
	import agentcore.crds.agent : Agent;
	import agentcore.reconcile.reconcile_driver : reconcileAgent;

	import httpkube : HttpKubeClient;
	import incluster : ClusterConfig;

	private Json reconcileFailedPod(string agentName, string jobJson, string podName, string podJson)
	{
		Json[] patches;
		auto settings = new HTTPServerSettings;
		settings.port = 0;
		settings.bindAddresses = ["127.0.0.1"];
		auto listener = listenHTTP(settings, (scope HTTPServerRequest req, scope HTTPServerResponse res) {
			const path = req.requestPath.toString();
			const jobName = "agent-job-" ~ agentName;
			if (req.method == HTTPMethod.GET && path == "/apis/batch/v1/namespaces/ai-agents/jobs/" ~ jobName)
			{
				res.writeBody(jobJson, "application/json");
				return;
			}
			if (req.method == HTTPMethod.GET && path == "/api/v1/namespaces/ai-agents/pods")
			{
				const items = podName.length ? `[{"metadata":{"name":"` ~ podName ~ `"}}]` : `[]`;
				res.writeBody(`{"items":` ~ items ~ `}`, "application/json");
				return;
			}
			if (req.method == HTTPMethod.GET && podName.length
				&& path == "/api/v1/namespaces/ai-agents/pods/" ~ podName)
			{
				if (podJson.length == 0)
				{
					res.statusCode = 404;
					res.writeBody(`{"kind":"Status","code":404}`, "application/json");
					return;
				}
				res.writeBody(podJson, "application/json");
				return;
			}
			if (req.method == HTTPMethod.GET && podName.length
				&& path == "/api/v1/namespaces/ai-agents/pods/" ~ podName ~ "/log")
			{
				res.writeBody("", "text/plain");
				return;
			}
			if (req.method == HTTPMethod.PATCH
				&& path == "/apis/agents.re-cinq.com/v1beta1/namespaces/ai-agents/agents/" ~ agentName ~ "/status")
			{
				patches ~= parseJsonString(req.bodyReader.readAllUTF8);
				res.writeBody("{}", "application/json");
				return;
			}
			res.statusCode = 404;
			res.writeBody(`{"kind":"Status","code":404}`, "application/json");
		});
		scope (exit)
			listener.stopListening();

		const apiBase = "http://127.0.0.1:" ~ listener.bindAddresses[0].port.to!string;
		auto client = new HttpKubeClient(ClusterConfig(apiBase, "tok", "", "", "ai-agents"));

		Agent agent;
		agent.metadata.name = agentName;
		agent.metadata.namespace = "ai-agents";
		agent.spec.stationRef = "stn";
		agent.status.phase = Phase.running;
		agent.status.jobName = "agent-job-" ~ agentName;

		reconcileAgent(client, "ai-agents", agent, "img", "2026-06-22T12:00:00Z", null);

		patches.length.should.equal(1);
		return patches[0]["status"];
	}
}

unittest // OOMKilled agent container under a 2Gi memory limit reports OOMKilled (memory limit 2Gi); BackoffLimitExceeded and exitCode 137
{
	const job = `{"status":{"conditions":[{"type":"Failed","status":"True","reason":"BackoffLimitExceeded"}]}}`;
	const pod = `{
		"metadata":{"name":"agent-job-run-oom-pod"},
		"spec":{"containers":[{"name":"agent","resources":{"limits":{"memory":"2Gi"}}}]},
		"status":{
			"phase":"Failed",
			"containerStatuses":[{
				"name":"agent",
				"state":{"terminated":{"exitCode":137,"reason":"OOMKilled"}}
			}]
		}
	}`;

	const status = reconcileFailedPod("run-oom", job, "agent-job-run-oom-pod", pod);

	status["phase"].get!string.should.equal("Failed");
	status["exitCode"].get!long.should.equal(137);
	status["failureReason"].get!string.should.equal("OOMKilled (memory limit 2Gi); BackoffLimitExceeded");
}

unittest // OOMKilled agent container without a memory limit reports OOMKilled; BackoffLimitExceeded
{
	const job = `{"status":{"conditions":[{"type":"Failed","status":"True","reason":"BackoffLimitExceeded"}]}}`;
	const pod = `{
		"metadata":{"name":"agent-job-run-oom-nolimit-pod"},
		"spec":{"containers":[{"name":"agent"}]},
		"status":{
			"phase":"Failed",
			"containerStatuses":[{
				"name":"agent",
				"state":{"terminated":{"exitCode":137,"reason":"OOMKilled"}}
			}]
		}
	}`;

	const status = reconcileFailedPod("run-oom-nolimit", job, "agent-job-run-oom-nolimit-pod", pod);

	status["phase"].get!string.should.equal("Failed");
	status["exitCode"].get!long.should.equal(137);
	status["failureReason"].get!string.should.equal("OOMKilled; BackoffLimitExceeded");
}

unittest // Evicted pod with a message reports Evicted: <message>; BackoffLimitExceeded
{
	const job = `{"status":{"conditions":[{"type":"Failed","status":"True","reason":"BackoffLimitExceeded"}]}}`;
	const pod = `{
		"metadata":{"name":"agent-job-run-evicted-pod"},
		"spec":{"containers":[{"name":"agent","resources":{"limits":{"memory":"2Gi"}}}]},
		"status":{
			"phase":"Failed",
			"reason":"Evicted",
			"message":"The node was low on resource: memory. Threshold quantity: 100Mi, available: 50Mi."
		}
	}`;

	const status = reconcileFailedPod("run-evicted", job, "agent-job-run-evicted-pod", pod);

	status["phase"].get!string.should.equal("Failed");
	status["failureReason"].get!string.should.equal(
		"Evicted: The node was low on resource: memory. Threshold quantity: 100Mi, available: 50Mi.; BackoffLimitExceeded");
}

unittest // Job past its deadline keeps today's DeadlineExceeded failureReason
{
	const job = `{"status":{"conditions":[{"type":"Failed","status":"True",`
		~ `"reason":"DeadlineExceeded","message":"Job was active longer than specified deadline"}]}}`;
	const pod = `{
		"metadata":{"name":"agent-job-run-deadline-pod"},
		"spec":{"containers":[{"name":"agent","resources":{"limits":{"memory":"2Gi"}}}]},
		"status":{
			"phase":"Failed",
			"reason":"DeadlineExceeded",
			"message":"Pod was active on the node longer than the specified deadline",
			"containerStatuses":[{
				"name":"agent",
				"state":{"terminated":{"exitCode":137,"reason":"Error"}}
			}]
		}
	}`;

	const status = reconcileFailedPod("run-deadline", job, "agent-job-run-deadline-pod", pod);

	status["phase"].get!string.should.equal("Failed");
	status["failureReason"].get!string.should.equal("DeadlineExceeded: Job was active longer than specified deadline");
}

unittest // GC'd pod keeps today's BackoffLimitExceeded failureReason
{
	const job = `{"status":{"conditions":[{"type":"Failed","status":"True","reason":"BackoffLimitExceeded"}]}}`;

	const status = reconcileFailedPod("run-gone", job, "", "");

	status["phase"].get!string.should.equal("Failed");
	status["failureReason"].get!string.should.equal("BackoffLimitExceeded");
}
