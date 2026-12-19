module agentcore.kube.jobspec;

import std.algorithm.iteration : filter;
import std.algorithm.searching : canFind, countUntil, find;
import std.algorithm.sorting : sort;
import std.array : array;
import std.conv : to;
import std.exception : enforce;
import std.range : retro;
import vibe.data.json;

import agentcore.crds.agent : Agent;
import agentcore.crds.agent_definition : AgentDefinition;
import agentcore.crds.agent_definition_spec : AgentDefinitionSpec;
import agentcore.crds.agent_resources : AgentResources, declaresEnvName;
import agentcore.crds.output_selector : OutputSelector;
import agentcore.crds.output_watch : OutputWatch;
import agentcore.crds.output_sink : OutputSink;
import agentcore.crds.conversation_ref : ConversationRef;
import agentcore.crds.enums : Execution, SinkType;
import agentcore.crds.repo_ref : RepoRef;
import agentcore.crds.input_file : InputFile;
import agentcore.crds.mcp_server : credentials;
import agentcore.crds.secret_ref : defaultSecretName, secretNameOf, secretsViolation;
import agentcore.crds.station : Station;
import agentcore.crds.serialization : toJson;
import agentcore.vendors.cliversion : cliVersionKey, cliVersionsConfigMapName;
import agentcore.vendors.select : agentForModel, agentSetupForModel;
import agentcore.vendors.base.agent : Agent_ = Agent, AgentEnv, AgentOptionalSecrets, AgentProviderSwitch, AgentSecretAliases, ConversationArgs;
import agentcore.vendors.realtime : RealtimeArgv, realtimeArgv;
import agentcore.kube.bundle : bundleRoot, initializerPath, supervisorPath;
import agentcore.crds.delivery_spec : opensPullRequest;
import agentcore.delivery.plan : outboxRoot, planFor;
import agentcore.core.env;
import agentcore.kube.quantity : parseCpuCores, parseMemoryBytes;
import agentcore.kube.jobs : jobNameFor, runJobName, safeName;
import agentcore.core.prompt : renderPrompt;
import agentcore.crds.api_group : crApiVersion;

enum agentContainerName = "agent";
enum initContainerName = "init";
enum bundleVolume = "agent";
/// The clone/edit workspace shared between init (clones as root) and agent (edits as
/// uid 1000). Init and agent are separate filesystems — without this volume the clone
/// dies with the init container's layer and the agent finds no repo.
enum workspaceVolume = "workspace";
/// The agent container's scratch /tmp: its root filesystem is read-only (#64), and agent
/// CLIs and the tools they run write temporary files there.
enum tmpVolume = "tmp";
/// A pull request delivery's volumes: the outbox the agent's supervisor drops the
/// bundle into and the courier reads, and the courier's own scratch HOME, which the
/// agent never mounts.
enum outboxVolume = "outbox";
enum courierVolume = "courier";
enum courierContainerName = "courier";
enum courierHome = "/courier";

/// Labels stamped on every run pod. `component=job` is the selector the
/// `agent-job-egress` NetworkPolicy matches on — without it the policy matches no
/// pods and the untrusted agent code gets unrestricted egress. The agent/station
/// labels make a run's pod traceable with `kubectl get pods -l`. The station and
/// agent-definition labels are also stamped on the Agent itself, so
/// `kubectl get agents -l agents.re-cinq.com/agent-definition=<name>` lists the runs
/// that still use a recipe before it is deleted.
enum labelComponent = "agents.re-cinq.com/component";
enum labelAgent = "agents.re-cinq.com/agent";
enum labelStation = "agents.re-cinq.com/station";
enum labelAgentDefinition = "agents.re-cinq.com/agent-definition";
enum componentJob = "job";
/// Set to `realtime` on a realtime run's pod: the controller proxies prompts only to
/// such pods, and the realtime NetworkPolicy admits the controller only to them.
enum labelExecution = "agents.re-cinq.com/execution";

/// How long a finished Job (and its pod) lingers before the TTL-after-finished GC
/// removes it. The controller reads the pod's exit code + captured stdout back into
/// the Agent status on the terminal transition, so this is the window it has to
/// observe a finished run. One hour comfortably survives a controller restart or
/// backlog; the trade-off is that finished pods linger that long (terminal, so only
/// an etcd object + node log disk — no CPU/memory), and history pruning already
/// cascade-deletes most of them sooner. Past the window the run is reported terminal
/// with a clear `failureReason` rather than silently losing the output.
enum jobTtlSeconds = 3600;

/// The non-root identity the agent container runs as. A concrete UID/GID (not
/// just `runAsNonRoot`) is required or the kubelet rejects a root-by-default base
/// image; `fsGroup` makes the shared bundle writable across the root init
/// container and the non-root main container.
enum agentUid = 1000;
enum agentGid = 1000;

/// The namespace Secret run credentials come from. Each `resources.secrets[].ref` is a key
/// inside it (e.g. ANTHROPIC_API_KEY), unless the entry names another agent Secret
/// (`secret`, `agent-secrets-<suffix>`); the operator creates the Secrets out-of-band and
/// kubelet resolves the keyRef at pod start, so the controller needs no Secret read permission.
enum agentSecretName = defaultSecretName;

/// The recipe a run executes: the definition's spec with the Agent's own values winning over
/// the recipe's, so the vendor choice, the request or CLI model, the init's env and the
/// run's wiring (repos, conversation, output, secrets, env) all agree. A run that sets none
/// of them gets the recipe as it is. Merging a run into its own result changes nothing.
AgentDefinitionSpec runRecipe(const Agent agent, AgentDefinitionSpec recipe) @safe pure nothrow
{
	const run = agent.spec;
	if (run.model.length)
		recipe.model = run.model;
	if (run.modelFallback.length)
		recipe.modelFallback = run.modelFallback;
	if (agent.status.modelFallback)
		recipe.model = recipe.modelFallback;
	if (run.repos.length)
		recipe.resources.repos = run.repos.dup;
	recipe.resources.conversation = withRunConversation(recipe.resources.conversation, run.conversation);
	recipe.resources.secrets = mergedByKey!(secret => secret.name)(recipe.resources.secrets, run.secrets);
	recipe.resources.env = mergedByKey!(variable => variable.name)(recipe.resources.env, run.env);
	if (run.output.sinks.length)
		recipe.output.sinks = run.output.sinks.dup;
	if (run.output.select.length)
		recipe.output.select = run.output.select.dup;
	recipe.output.watch = mergedByKey!(watch => watch.event)(recipe.output.watch, run.output.watch);
	return recipe;
}

/// `recipe` with each field the run sets taken from `run`.
private ConversationRef withRunConversation(ConversationRef recipe, const ConversationRef run) @safe pure nothrow
{
	if (run.source.length)
		recipe.source = run.source;
	if (run.id.length)
		recipe.id = run.id;
	if (run.pin.length)
		recipe.pin = run.pin;
	if (run.headersSecret.length)
		recipe.headersSecret = run.headersSecret;
	return recipe;
}

/// `recipe` with every entry of `run` in it: an entry replaces the recipe's entry of the
/// same key where there is one, and is added after the recipe's otherwise.
private T[] mergedByKey(alias keyOf, T)(const T[] recipe, const T[] run) @safe pure nothrow
{
	T[] merged = recipe.dup;
	foreach (entry; run)
	{
		const position = merged.countUntil!(existing => keyOf(existing) == keyOf(entry));
		if (position < 0)
			merged ~= entry;
		else
			merged[position] = entry;
	}
	return merged;
}

/**
 * Build the `batch/v1` Job the controller creates for one Agent run. Pure: the
 * driver hands in the resolved Station + AgentDefinition and the agent image
 * whose init container injects the runtime, and this assembles the Job JSON with
 * no I/O. It starts from the Station's `PodTemplateSpec`, overrides the container
 * named `agent` to run the supervisor + the adapter's argv, injects the run env,
 * and adds the init container, the bundle volume, and the security contexts.
 *
 * A realtime recipe runs the supervisor in realtime mode instead: `realtimeToken` is the
 * bearer the controller will present, the pod serves prompts on `defaultRealtimePort`,
 * and the conversation is resumed from the Agent's `resumeSession`.
 */
Json buildJob(Agent agent, Station station, AgentDefinition definition, string agentImage,
	string realtimeToken = "")
{
	auto recipe = runRecipe(agent, definition.spec);
	const violation = templateViolation(station.spec.template_, recipe);
	enforce(violation.length == 0, violation);
	const unreadable = secretsViolation(recipe.resources.secrets);
	enforce(unreadable.length == 0, unreadable);
	const prompt = renderPrompt(recipe.prompt, agent.spec.parameters);
	// The conversation to continue rides into the argv: the adapter decides whether it
	// is a flag or a subcommand, and adds a pin when its CLI supports one.
	auto vendor = agentForModel(recipe.model);
	const realtime = recipe.execution == Execution.realtime;
	if (realtime)
		recipe.resources.conversation = realtimeConversation(recipe.resources.conversation,
			agent.spec.resumeSession, agent.metadata.uid, vendor);
	const conversation = recipe.resources.conversation;
	// Continue `id` but SAVE AS `pin`: a fork leaves the original intact and
	// independently resumable, which is what makes rewinding to an earlier run possible.
	// A realtime resume saves back under the id it continues, so it is no fork.
	const conv = ConversationArgs(conversation.id,
		realtime && conversation.id.length ? "" : conversation.pin);
	const session = realtime ? realtimeArgv(vendor, recipe, conv) : RealtimeArgv.init;
	auto argv = realtime ? session.first.dup : vendor.command(recipe, prompt, conv);
	auto env = runEnv(agent, station, recipe, vendorEnv(cast(Object) vendor),
		vendorSecretAliases(cast(Object) vendor), vendorProviderSecrets(cast(Object) vendor));
	if (realtime)
		env = withRealtimeEnv(env, session, recipe.realtime.idleTimeoutMinutes, realtimeToken,
			conversation.id.length ? "" : prompt);
	const delivering = opensPullRequest(recipe.delivery);
	if (delivering)
		env = withLiteral(env, envDelivery, toJson(planFor(agent, recipe)).toString());

	// A delivering run's agent gets nothing that can push: the init clones with the
	// token and the courier pushes with it, each in a container the agent cannot reach.
	auto template_ = wirePodTemplate(deepCopy(station.spec.template_), commandFor(argv),
		delivering ? withoutGitCredentials(env, recipe.resources.repos) : env,
		initEnv(env, agent.spec.files, recipe), agentImage);
	template_ = withRunMetadata(template_, agent, station);
	if (realtime)
		template_ = servingPrompts(template_);
	if (delivering)
		template_ = withCourier(template_, withLiteral(env, homeEnv, courierHome), agentImage);

	const deadlineMinutes = effectiveDeadlineMinutes(station.spec.deadlineMinutes);

	Json[string] spec;
	spec["ttlSecondsAfterFinished"] = Json(jobTtlSeconds);
	spec["activeDeadlineSeconds"] = Json(long(deadlineMinutes) * 60);
	spec["backoffLimit"] = Json(0);
	spec["template"] = template_;

	Json[string] job;
	job["apiVersion"] = Json("batch/v1");
	job["kind"] = Json("Job");
	job["metadata"] = jobMeta(agent, runJobName(agent));
	job["spec"] = Json(spec);
	return Json(job);
}

/// A realtime run's conversation: it continues `resumeSession` and saves back under it,
/// or, starting fresh, saves under the Agent's uid when the CLI accepts a pinned id
/// (otherwise under the id the CLI announces, which only the supervisor learns).
ConversationRef realtimeConversation(ConversationRef conversation, string resumeSession, string agentUid,
	const Agent_ vendor) @safe
{
	const canPin = vendor.pinConversationArgs(agentUid).length > 0;
	conversation.id = resumeSession;
	conversation.pin = resumeSession.length ? resumeSession : canPin ? agentUid : "";
	return conversation;
}

/// `env` plus the supervisor's realtime settings: how it drives the CLI, when it idles
/// out, the bearer it accepts, the first prompt, and the argv of later turns.
private Json withRealtimeEnv(Json env, const RealtimeArgv session, int idleTimeoutMinutes, string token,
	string firstPrompt)
{
	enforce(token.length, "a realtime run needs a prompt token");
	auto vars = env.get!(Json[]).dup;
	vars ~= literalEnv(envRealtimeStyle, session.stdin ? "stdin" : "turn");
	vars ~= literalEnv(envRealtimeIdleMs, (long(idleTimeoutMinutes) * 60_000).to!string);
	vars ~= literalEnv(envRealtimeToken, token);
	vars ~= literalEnv(envRealtimePrompt, firstPrompt);
	if (session.next.length)
		vars ~= literalEnv(envRealtimeNextArgv, serializeToJsonString(session.next));
	return Json(vars);
}

/// `env` with `name` set to `value`, replacing any entry of that name.
private Json withLiteral(Json env, string name, string value)
{
	auto vars = env.get!(Json[]).filter!(entry => entry["name"].get!string != name).array;
	return Json(vars ~ [literalEnv(name, value)]);
}

/// `env` without anything that can push: every entry resolving a repo's token key (its
/// own variable, the `GH_TOKEN` alias, a vendor alias or recipe secret reading the same
/// key) and the broker's credential and URL.
private Json withoutGitCredentials(Json env, const RepoRef[] repos)
{
	bool pushCapable(Json entry)
	{
		const name = entry["name"].get!string;
		const key = secretKeyOf(entry);
		return name == envGitCredential || name == envGitCredentialUrl
			|| (key.length && repos.canFind!(repo => repo.tokenSecret == key));
	}

	return Json(env.get!(Json[]).filter!(entry => !pushCapable(entry)).array);
}

/// The agent-secrets key an env entry resolves, or "" for a literal or field entry.
private string secretKeyOf(Json entry)
{
	if ("valueFrom" !in entry || "secretKeyRef" !in entry["valueFrom"])
		return "";
	return entry["valueFrom"]["secretKeyRef"]["key"].get!string;
}

/// `template_` with the courier added: a container of the agent image running
/// `ai-agent-init courier` with the full run env (`env`, token included), the outbox
/// mounted read-only, and its own scratch HOME. The agent container mounts the outbox
/// to leave the bundle there. A regular container, not a native sidecar: it must
/// outlive the agent to push, and the Job completes once both have exited.
private Json withCourier(Json template_, Json env, string agentImage)
{
	auto pod = template_;
	auto stationContainers = pod["spec"]["containers"].get!(Json[]);

	Json[] containers;
	foreach (container; stationContainers)
	{
		if (isAgentContainer(container))
			container["volumeMounts"] = Json(container["volumeMounts"].get!(Json[])
				~ [reservedMount(outboxVolume, outboxRoot)]);
		containers ~= container;
	}
	containers ~= courierContainer(agentImage, env);
	pod["spec"]["containers"] = Json(containers);
	pod["spec"]["volumes"] = Json(pod["spec"]["volumes"].get!(Json[])
		~ [emptyDirVolume(outboxVolume), emptyDirVolume(courierVolume)]);
	// The courier runs as the agent's uid, so a shared PID namespace would let the agent
	// read the courier's token from /proc/<pid>/environ.
	pod["spec"]["shareProcessNamespace"] = Json(false);
	return pod;
}

/// The courier runs as the agent uid, like the agent, and is sized like the init: both
/// move the whole repository.
private Json courierContainer(string agentImage, Json env)
{
	auto outbox = reservedMount(outboxVolume, outboxRoot);
	outbox["readOnly"] = true;

	Json[string] container;
	container["name"] = Json(courierContainerName);
	container["image"] = Json(agentImage);
	container["command"] = Json([Json(initializerPath), Json("courier")]);
	container["env"] = env;
	container["volumeMounts"] = Json([outbox, reservedMount(courierVolume, courierHome)]);
	container["securityContext"] = nonRootSecurity();
	container["resources"] = initResources();
	return Json(container);
}

/// `template_` with its pod labelled realtime and its agent container exposing the
/// supervisor's prompt port.
private Json servingPrompts(Json template_)
{
	auto pod = template_;
	pod["metadata"]["labels"][labelExecution] = "realtime";
	Json[] containers;
	foreach (container; pod["spec"]["containers"].get!(Json[]))
	{
		if (isAgentContainer(container))
			container["ports"] = withPromptPort(container);
		containers ~= container;
	}
	pod["spec"]["containers"] = Json(containers);
	return pod;
}

private Json withPromptPort(Json container)
{
	Json[] ports = ("ports" in container && container["ports"].type == Json.Type.array)
		? container["ports"].get!(Json[]).dup : null;
	Json[string] prompt;
	prompt["name"] = Json("realtime");
	prompt["containerPort"] = Json(defaultRealtimePort);
	prompt["protocol"] = Json("TCP");
	ports ~= Json(prompt);
	return Json(ports);
}

/// A deadlineMinutes of 0 (explicitly set, or slipped past the schema-only @Minimum)
/// would render activeDeadlineSeconds 0, which the Job controller treats as an
/// already-exceeded deadline and fails the run instantly. Hold it to at least a minute.
int effectiveDeadlineMinutes(int requested) @safe pure nothrow
{
	return requested < 1 ? 1 : requested;
}

/// The supervisor's deadline for a run whose Job gets `deadlineMinutes`: the Job's own
/// window less `deadlineMarginMs`, so the supervisor forces the agent down and emits its
/// terminal event before the kubelet kills the pod at the Job deadline (#48).
long supervisorDeadlineMs(int deadlineMinutes) @safe pure nothrow
{
	return long(effectiveDeadlineMinutes(deadlineMinutes)) * 60_000 - deadlineMarginMs;
}

private Json deepCopy(Json value)
{
	return parseJsonString(value.toString());
}

/// Merge the run labels into the pod template's metadata, preserving anything the
/// Station's template already carries (ours win on the run keys).
private Json withRunMetadata(Json template_, Agent agent, Station station)
{
	auto pod = template_;
	Json meta = ("metadata" in pod && pod["metadata"].type == Json.Type.object)
		? pod["metadata"] : Json.emptyObject;
	Json labels = ("labels" in meta && meta["labels"].type == Json.Type.object)
		? meta["labels"] : Json.emptyObject;
	labels[labelComponent] = componentJob;
	labels[labelAgent] = safeName(agent.metadata.name);
	labels[labelStation] = safeName(station.metadata.name);
	labels[labelAgentDefinition] = safeName(station.spec.agentDefRef);
	meta["labels"] = labels;
	pod["metadata"] = meta;
	return pod;
}

/**
 * The PodDisruptionBudget that keeps evictions off a live run's pod. A run is one-shot
 * (`backoffLimit` 0), so a cluster-autoscaler scale-down or a node upgrade that evicts
 * it mid-run fails the whole attempt with `BackoffLimitExceeded` and no output.
 *
 * Not the `cluster-autoscaler.kubernetes.io/safe-to-evict: "false"` annotation: on GKE
 * Autopilot that also makes the pod an extended-duration pod, which gets a node of its
 * own, so every run started and drained a node.
 *
 * `minAvailable: 1` and not `maxUnavailable: 0`: a Job has no scale subresource, and
 * Kubernetes accepts only an integer `minAvailable` for such pods. It is named for the
 * Agent's first Job, and selects by Agent so a model fallback's Job is covered too; its
 * Agent owner means pruning the Agent removes it.
 */
Json buildRunDisruptionBudget(Agent agent)
{
	Json[string] matchLabels;
	matchLabels[labelComponent] = Json(componentJob);
	matchLabels[labelAgent] = Json(safeName(agent.metadata.name));

	Json[string] selector;
	selector["matchLabels"] = Json(matchLabels);

	Json[string] spec;
	spec["minAvailable"] = Json(1);
	spec["selector"] = Json(selector);

	Json[string] budget;
	budget["apiVersion"] = Json("policy/v1");
	budget["kind"] = Json("PodDisruptionBudget");
	budget["metadata"] = jobMeta(agent, jobNameFor(agent.metadata.name));
	budget["spec"] = Json(spec);
	return Json(budget);
}

private Json jobMeta(Agent agent, string name)
{
	Json[string] owner;
	owner["apiVersion"] = Json(crApiVersion);
	owner["kind"] = Json("Agent");
	owner["name"] = Json(agent.metadata.name);
	owner["uid"] = Json(agent.metadata.uid);
	owner["controller"] = Json(true);
	owner["blockOwnerDeletion"] = Json(true);

	Json[string] meta;
	meta["name"] = Json(name);
	meta["namespace"] = Json(agent.metadata.namespace);
	meta["ownerReferences"] = Json([Json(owner)]);
	return Json(meta);
}

private Json[] commandFor(string[] argv)
{
	Json[] command = [Json(supervisorPath), Json("--")];
	foreach (arg; argv)
		command ~= Json(arg);
	return command;
}

private Json wirePodTemplate(Json template_, Json[] command, Json env, Json initEnv_,
	string agentImage)
{
	auto pod = template_;
	auto spec = pod["spec"];

	Json[] containers;
	foreach (container; spec["containers"].get!(Json[]))
	{
		if (isAgentContainer(container))
		{
			container["command"] = Json(command);
			container["env"] = env;
			container["volumeMounts"] = withBundleMount(container);
			container["securityContext"] = agentSecurity();
			if (!("resources" in container))
				container["resources"] = agentResources();
		}
		containers ~= container;
	}
	spec["containers"] = Json(containers);
	spec["initContainers"] = Json([initContainer(agentImage, initEnv_)]);
	spec["volumes"] = withBundleVolume(spec);
	spec["restartPolicy"] = Json("Never");
	spec["securityContext"] = podSecurity();
	// The run needs no Kubernetes API access; don't mount a SA token into a pod that
	// executes untrusted agent code.
	spec["automountServiceAccountToken"] = Json(false);

	pod["spec"] = spec;
	return pod;
}

private bool isAgentContainer(Json container)
{
	return container.type == Json.Type.object && ("name" in container)
		&& container["name"].get!string == agentContainerName;
}

private bool jsonIsTrue(Json value)
{
	return value.type == Json.Type.bool_ && value.get!bool;
}

/// Why `template_` cannot become the run pod for `recipe`, or "". `buildJob` enforces it,
/// and the reconcile driver checks it before starting a run, so a template that can never
/// run fails the Agent instead of being retried on every reconcile.
string templateViolation(Json template_, const AgentDefinitionSpec recipe)
{
	const shape = templateShapeViolation(template_);
	if (shape.length)
		return shape;
	auto spec = template_["spec"];
	auto containers = spec["containers"].get!(Json[]);
	auto violations = [
		hostNamespaceViolation(spec),
		hostPathViolation(spec),
		privilegedViolation(containers),
		agentContainerViolation(containers),
		opensPullRequest(recipe.delivery) ? courierNameViolation(containers) : "",
		recipe.execution == Execution.realtime ? promptPortViolation(containers) : "",
	].find!(violation => violation.length > 0);
	return violations.length ? violations[0] : "";
}

private string templateShapeViolation(Json template_)
{
	if (template_.type != Json.Type.object)
		return "Station template must be an object";
	if ("spec" !in template_)
		return "Station template needs a spec";
	auto spec = template_["spec"];
	if (spec.type != Json.Type.object || ("containers" !in spec) || spec["containers"].type != Json.Type.array)
		return "Station template.spec.containers is required";
	return "";
}

// The Station template is an x-kubernetes-preserve-unknown-fields passthrough, so a
// Station author can smuggle a node escape into a pod that runs untrusted agent code:
// host namespaces, a hostPath volume onto the node filesystem, or a privileged
// sidecar. PSA `baseline` on the namespace blocks the host namespaces and the
// privileged container at admission, but NOT the hostPath volume (that needs
// `restricted`, which the root init container can't satisfy) — so reject all three
// here. An agent run never legitimately needs any of them.
private string hostNamespaceViolation(Json spec)
{
	auto enabled = ["hostNetwork", "hostPID", "hostIPC"].find!(field => (field in spec) && jsonIsTrue(spec[field]));
	return enabled.length ? "Station template must not enable " ~ enabled[0] ~ " on an agent run pod" : "";
}

private string hostPathViolation(Json spec)
{
	if (("volumes" !in spec) || spec["volumes"].type != Json.Type.array)
		return "";
	const mountsHost = spec["volumes"].get!(Json[]).canFind!(volume =>
		volume.type == Json.Type.object && ("hostPath" in volume));
	return mountsHost ? "Station template must not mount a hostPath volume into an agent run pod" : "";
}

private string privilegedViolation(Json[] containers)
{
	const privileged = containers.canFind!(container => ("securityContext" in container)
		&& ("privileged" in container["securityContext"]) && jsonIsTrue(container["securityContext"]["privileged"]));
	return privileged ? "Station template container must not be privileged" : "";
}

private string agentContainerViolation(Json[] containers)
{
	return containers.canFind!(container => isAgentContainer(container)) ? ""
		: "Station template has no container named '" ~ agentContainerName ~ "'";
}

private string courierNameViolation(Json[] containers)
{
	return containers.canFind!(container => isNamed(container, courierContainerName))
		? "Station template already has a container named '" ~ courierContainerName
			~ "', which a pull request delivery runs as" : "";
}

private string promptPortViolation(Json[] containers)
{
	auto agent = containers.find!(container => isAgentContainer(container));
	if (!agent.length || ("ports" !in agent[0]) || agent[0]["ports"].type != Json.Type.array)
		return "";
	const clashes = agent[0]["ports"].get!(Json[]).canFind!(port => ("containerPort" in port)
		&& port["containerPort"].to!long == defaultRealtimePort);
	return clashes ? "Station template's agent container already uses port " ~ defaultRealtimePort.to!string
		~ ", which a realtime run serves prompts on" : "";
}

private Json reservedMount(string name, string path)
{
	Json[string] mount;
	mount["name"] = Json(name);
	mount["mountPath"] = Json(path);
	return Json(mount);
}

private Json withBundleMount(Json container)
{
	Json[] mounts;
	if (auto existing = "volumeMounts" in container)
		if (existing.type == Json.Type.array)
			foreach (m; (*existing).get!(Json[]))
				if (!isReservedVolume(m))
					mounts ~= m;
	mounts ~= reservedMount(bundleVolume, bundleRoot);
	mounts ~= reservedMount(workspaceVolume, defaultWorkspace);
	mounts ~= reservedMount(tmpVolume, "/tmp");
	return Json(mounts);
}

/// Whether `entry` is an object with a `name` field equal to `name`. Used to drop a
/// Station-supplied volume/mount that collides with the bundle's reserved `agent`
/// name so the assembled pod carries exactly one — the kubelet rejects duplicates.
private bool isNamed(Json entry, string name)
{
	return entry.type == Json.Type.object && ("name" in entry)
		&& entry["name"].type == Json.Type.string && entry["name"].get!string == name;
}

/// Whether `entry` (a volume or a mount) takes a name the run pod reserves for itself.
private bool isReservedVolume(Json entry)
{
	return [bundleVolume, workspaceVolume, tmpVolume, outboxVolume, courierVolume].canFind!(name => isNamed(entry, name));
}

private Json emptyDirVolume(string name)
{
	Json[string] volume;
	volume["name"] = Json(name);
	volume["emptyDir"] = Json.emptyObject;
	return Json(volume);
}

private Json withBundleVolume(Json spec)
{
	Json[] volumes;
	if (auto existing = "volumes" in spec)
		if (existing.type == Json.Type.array)
			foreach (v; (*existing).get!(Json[]))
				if (!isReservedVolume(v))
					volumes ~= v;
	volumes ~= emptyDirVolume(bundleVolume);
	volumes ~= emptyDirVolume(workspaceVolume);
	volumes ~= emptyDirVolume(tmpVolume);
	return Json(volumes);
}

private Json initContainer(string agentImage, Json env)
{
	Json[string] container;
	container["name"] = Json(initContainerName);
	container["image"] = Json(agentImage);
	container["env"] = env;
	container["volumeMounts"] = Json([
		reservedMount(bundleVolume, bundleRoot),
		reservedMount(workspaceVolume, defaultWorkspace),
	]);
	container["securityContext"] = initSecurity();
	container["resources"] = initResources();
	return Json(container);
}

// The init container provisions the shared bundle as root — it chowns the volume
// roots to the agent uid and, on a base image that lacks git, installs it via the
// distro package manager (which drops to an unprivileged fetch user mid-install).
// That needs a few capabilities from the default set but not all of it, and never
// privilege escalation through a setuid binary.
private Json initSecurity()
{
	Json[string] caps;
	caps["drop"] = Json([Json("ALL")]);
	caps["add"] = Json([
		Json("CHOWN"), Json("DAC_OVERRIDE"), Json("FOWNER"),
		Json("SETUID"), Json("SETGID"),
	]);

	Json[string] security;
	security["runAsUser"] = Json(0);
	security["allowPrivilegeEscalation"] = Json(false);
	security["capabilities"] = Json(caps);
	security["seccompProfile"] = runtimeDefaultSeccomp();
	return Json(security);
}

private Json nonRootSecurity()
{
	Json[string] caps;
	caps["drop"] = Json([Json("ALL")]);

	Json[string] security;
	security["runAsNonRoot"] = Json(true);
	security["runAsUser"] = Json(agentUid);
	security["runAsGroup"] = Json(agentGid);
	security["allowPrivilegeEscalation"] = Json(false);
	security["capabilities"] = Json(caps);
	security["seccompProfile"] = runtimeDefaultSeccomp();
	return Json(security);
}

/// The agent container runs untrusted code, so on top of the non-root baseline its image
/// is read-only: everything it may write is a volume the pod owns.
private Json agentSecurity()
{
	auto security = nonRootSecurity();
	security["readOnlyRootFilesystem"] = Json(true);
	return security;
}

private Json podSecurity()
{
	Json[string] security;
	security["fsGroup"] = Json(agentGid);
	security["seccompProfile"] = runtimeDefaultSeccomp();
	return Json(security);
}

private Json runtimeDefaultSeccomp()
{
	Json[string] seccomp;
	seccomp["type"] = Json("RuntimeDefault");
	return Json(seccomp);
}

/// What a run's agent container requests, in cores and bytes.
struct PodRequests
{
	double cpuCores = 0;
	double memoryBytes = 0;
}

/// The CPU and memory the agent container of a Station's pod template requests, or the
/// defaults `wirePodTemplate` gives a container that sets no `resources`; a request the
/// container's resources omit counts as 0, as Kubernetes would schedule it.
PodRequests agentPodRequests(Json template_)
{
	Json resources = agentResources();
	Json[] containers = templateShapeViolation(template_).length ? [] : template_["spec"]["containers"].get!(Json[]);
	foreach (container; containers.filter!(container => isAgentContainer(container) && ("resources" in container)))
		resources = container["resources"];
	PodRequests requests;
	if (resources.type != Json.Type.object || !("requests" in resources)
		|| resources["requests"].type != Json.Type.object)
		return requests;
	const asked = resources["requests"];
	if ("cpu" in asked)
		requests.cpuCores = parseCpuCores(asked["cpu"].to!string);
	if ("memory" in asked)
		requests.memoryBytes = parseMemoryBytes(asked["memory"].to!string);
	return requests;
}

/// Default requests/limits for the agent container when the Station template sets
/// none, so an untrusted run is Burstable (not BestEffort) and memory-bounded — it
/// cannot starve the node. An operator overrides by setting `resources` on the
/// Station's agent container. No CPU limit: a memory limit gives OOM protection
/// without throttling legitimate agent work.
private Json agentResources()
{
	Json[string] requests;
	requests["cpu"] = Json("100m");
	requests["memory"] = Json("256Mi");
	Json[string] limits;
	limits["memory"] = Json("2Gi");
	Json[string] resources;
	resources["requests"] = Json(requests);
	resources["limits"] = Json(limits);
	return Json(resources);
}

/// Requests/limits for the init container so it is Burstable, not BestEffort — a
/// BestEffort init is the kernel OOM-killer's first target under node memory
/// pressure. The limit must cover the real agent's prerequisite install: the
/// Claude CLI installer (curl https://claude.ai/install.sh | bash) runs a native
/// binary whose `install` step embeds a JS runtime and peaks past 512Mi, so the
/// request stays modest while the limit gives that transient spike real headroom.
/// The mock agent bakes its CLI in and never installs, which is why CI did not
/// surface the OOM.
private Json initResources()
{
	Json[string] requests;
	requests["cpu"] = Json("50m");
	requests["memory"] = Json("128Mi");
	Json[string] limits;
	limits["memory"] = Json("2Gi");
	Json[string] resources;
	resources["requests"] = Json(requests);
	resources["limits"] = Json(limits);
	return Json(resources);
}

private Json literalEnv(string name, string value)
{
	Json[string] entry;
	entry["name"] = Json(name);
	entry["value"] = Json(value);
	return Json(entry);
}

/// An env entry resolving `key` of the named Secret or ConfigMap (`refKind` is
/// `secretKeyRef` or `configMapKeyRef`) at pod start.
private Json keyRefEnv(string refKind, string source, string name, string key, bool optional)
{
	Json[string] keyRef;
	keyRef["name"] = Json(source);
	keyRef["key"] = Json(key);
	keyRef["optional"] = Json(optional);
	Json[string] from;
	from[refKind] = Json(keyRef);
	Json[string] entry;
	entry["name"] = Json(name);
	entry["valueFrom"] = Json(from);
	return Json(entry);
}

/// An env entry resolving `key` of the Secret `secretName` at pod start.
private Json secretEnv(string name, string key, bool optional = false, string secretName = agentSecretName)
{
	return keyRefEnv("secretKeyRef", secretName, name, key, optional);
}

/// An optional env entry resolving `key` of the versions ConfigMap at pod start.
private Json configMapEnv(string name, string key)
{
	return keyRefEnv("configMapKeyRef", cliVersionsConfigMapName, name, key, true);
}

/// The init container's env: the run env plus what only the init needs — the
/// run's input-file references (AGENT_FILES) and the header secrets they name. The
/// agent container never sees either, so a download credential stays out of the
/// environment the untrusted agent runs in. Each `headers_secret` is injected as an
/// env var of the same name (the sink convention), replacing any run-env entry of that
/// name so it always resolves the key it names; a controller-owned name is blanked, as
/// for sinks, so it can never resolve to the controller's own value. The skills
/// registry's credential rides here too, under the controller's own name, and so does the
/// version of the CLI to install, unless the vendor installs none.
private Json initEnv(Json runEnv_, const InputFile[] declared, const AgentDefinitionSpec recipe)
{
	auto entries = withInputFiles(runEnv_, declared).get!(Json[]).dup;
	if (recipe.resources.skillsSourceAuthorizationSecret.length)
		entries ~= secretEnv(envSkillsAuthorization, recipe.resources.skillsSourceAuthorizationSecret);
	auto setup = agentSetupForModel(recipe.model);
	if (setup.installSteps.length)
		entries ~= configMapEnv(envCliVersion, cliVersionKey(setup.name));
	return Json(entries);
}

private Json withInputFiles(Json runEnv_, const InputFile[] declared)
{
	if (declared.length == 0)
		return runEnv_;

	auto files = declared.dup;
	bool[string] headerSecrets;
	foreach (ref file; files)
	{
		if (isReservedEnvName(file.headersSecret))
			file.headersSecret = "";
		if (file.headersSecret.length)
			headerSecrets[file.headersSecret] = true;
	}

	Json[] env;
	foreach (entry; runEnv_.get!(Json[]))
		if (entry["name"].get!string !in headerSecrets)
			env ~= entry;
	env ~= literalEnv(envFiles, toJson(files).toString());
	// Sorted, so the same Agent always renders the same Job.
	foreach (name; headerSecrets.keys.sort)
		env ~= secretEnv(name, name);
	return Json(env);
}

/// The env the vendor's CLI needs by default; empty for a vendor that adds none.
private string[string] vendorEnv(const Object vendor) @safe
{
	auto withEnv = cast(const AgentEnv) vendor;
	return withEnv is null ? null : withEnv.env;
}

/// The secret aliases the vendor's CLI needs; empty for a vendor that adds none.
private string[string] vendorSecretAliases(const Object vendor) @safe
{
	auto withAliases = cast(const AgentSecretAliases) vendor;
	return withAliases is null ? null : withAliases.secretAliases;
}

/// The agent-secrets keys a vendor offers a pod: `secrets` for another provider, its key header included, and its own `vendorKey`.
/// `switched` when the provider is chosen by `AGENT_PROVIDER`, which is then offered too.
private struct ProviderSecretKeys
{
	string[] secrets;
	string vendorKey;
	bool switched;
}

/// The secret keys the vendor's CLI needs for another provider; `.init` for a vendor without either hook.
private ProviderSecretKeys vendorProviderSecrets(const Object vendor) @safe
{
	if (auto withProvider = cast(const AgentProviderSwitch) vendor)
		return ProviderSecretKeys(withProvider.providerSecrets ~ withProvider.keyHeaderSecret, withProvider.vendorKey, true);
	if (auto withOptional = cast(const AgentOptionalSecrets) vendor)
		return ProviderSecretKeys(withOptional.optionalSecrets.dup, withOptional.vendorKey);
	return ProviderSecretKeys.init;
}

private Json runEnv(Agent agent, Station station, AgentDefinitionSpec recipe,
	const string[string] vendorDefaults, const string[string] secretAliases,
	const ProviderSecretKeys provider)
{
	Json[] env;

	void strVar(string name, string value)
	{
		env ~= literalEnv(name, value);
	}

	void fieldVar(string name, string fieldPath)
	{
		Json[string] fieldRef;
		fieldRef["fieldPath"] = Json(fieldPath);
		Json[string] from;
		from["fieldRef"] = Json(fieldRef);
		Json[string] entry;
		entry["name"] = Json(name);
		entry["valueFrom"] = Json(from);
		env ~= Json(entry);
	}

	void secretVar(string name, string key, bool optional = false, string secretName = agentSecretName)
	{
		env ~= secretEnv(name, key, optional, secretName);
	}

	// An http sink's `headers_secret` names a key in the agent-secrets Secret holding the
	// auth headers, injected below as an env var of the same name. A name colliding with a
	// controller-owned var is dropped up front — on the serialized sinks too, not just the
	// env injection: otherwise the pod's `sinkHeaders()` would still resolve that reserved
	// name from the environment (where it holds the controller's value) and post it to the
	// sink as an auth header. Blanking it here makes pod-side resolution return "".
	auto sinks = recipe.output.sinks.dup;
	foreach (ref sink; sinks)
		if (sink.type == SinkType.http && isReservedEnvName(sink.headersSecret))
			sink.headersSecret = "";

	strVar(envSinks, sinksJson(sinks));
	bool[string] secretsInjected;
	foreach (sink; sinks)
		if (sink.type == SinkType.http && sink.headersSecret.length
			&& sink.headersSecret !in secretsInjected)
		{
			secretVar(sink.headersSecret, sink.headersSecret);
			secretsInjected[sink.headersSecret] = true;
		}
	// Each mcp_servers header and stdio env names an agent-secrets key; inject it as a
	// secretKeyRef env under the shell-safe name every vendor adapter references from its
	// MCP config (McpCredential.envVar). Without it the CLI connects with no credential.
	foreach (server; recipe.resources.mcpServers)
		foreach (credential; credentials(server))
			if (!isReservedEnvName(credential.envVar) && credential.envVar !in secretsInjected)
			{
				secretVar(credential.envVar, credential.secret);
				secretsInjected[credential.envVar] = true;
			}
	// The servers themselves, for a vendor whose CLI reads them from a settings file the
	// init writes (gemini-cli has no MCP flag). Names and URLs only: the credential is
	// the env var above, which the CLI expands when it loads the file.
	if (recipe.resources.mcpServers.length)
		strVar(envMcpServers, toJson(recipe.resources.mcpServers).toString());
	if (recipe.maxTurns > 0)
		strVar(envMaxTurns, recipe.maxTurns.to!string);
	strVar(envRepos, reposJson(recipe.resources.repos));
	// The recipe's skill names + registry URL — the init fetches each named skill and
	// the settings from `<skillsSource>/...` into $HOME/.claude so headless claude
	// (HOME=/agent) auto-loads them. Names emitted as "[]" when none; the source is
	// what gates the fetch (empty ⇒ off).
	strVar(envSkills, skillsJson(recipe.resources.skills));
	strVar(envSkillsSource, recipe.resources.skillsSource);
	// A previous run to continue: the init restores its state, the adapter resumes it.
	// The conversation registry's auth, injected exactly as a sink's is: the referenced
	// key becomes an env var of the SAME NAME, which the pod resolves back through
	// headerLines. Without this the restore fetch and the save POST go out with no
	// Authorization header — and a declared-but-inert field is precisely the failure
	// this codebase keeps paying for (a recipe that looks configured and does nothing).
	// A reserved name is blanked for the same reason sinks blank theirs: it would
	// otherwise resolve to the controller's own value and be posted as an auth header.
	auto conversation = recipe.resources.conversation;
	if (isReservedEnvName(conversation.headersSecret))
		conversation.headersSecret = "";
	if (conversation.headersSecret.length && conversation.headersSecret !in secretsInjected)
	{
		secretVar(conversation.headersSecret, conversation.headersSecret);
		secretsInjected[conversation.headersSecret] = true;
	}
	strVar(envConversationAuth, conversation.headersSecret);
	strVar(envConversationSource, recipe.resources.conversation.source);
	strVar(envConversationId, recipe.resources.conversation.id);
	strVar(envConversationPin, recipe.resources.conversation.pin);
	// The supervisor's own deadline, set inside the Job's activeDeadlineSeconds so a
	// wedged agent is terminated — and reported — by the supervisor rather than silently
	// killed with the pod (#48).
	strVar(envDeadlineMs, supervisorDeadlineMs(station.spec.deadlineMinutes).to!string);
	// A repo's token_secret names an agent-secrets key holding its git credential; inject it
	// as a secretKeyRef env of the same name so the init container's clone authenticates.
	// Without it the clone runs with an empty token and fails "Invalid username or token".
	foreach (repo; recipe.resources.repos)
		if (repo.tokenSecret.length && !isReservedEnvName(repo.tokenSecret)
			&& repo.tokenSecret !in secretsInjected)
		{
			secretVar(repo.tokenSecret, repo.tokenSecret);
			secretsInjected[repo.tokenSecret] = true;
		}
	// `gh` (and every tool reading the conventional variable) authenticates via GH_TOKEN;
	// the per-task key carries a run-scoped name, so the first repo credential is also
	// aliased to the standard name — without it the agent's gh calls run unauthenticated
	// and 404 on private repos. `gh` reads GH_ENTERPRISE_TOKEN instead on a GitHub
	// Enterprise Server host, so the credential gets that name too, whatever the repo's host.
	foreach (repo; recipe.resources.repos)
		if (repo.tokenSecret.length)
		{
			if ("GH_TOKEN" !in secretsInjected)
			{
				secretVar("GH_TOKEN", repo.tokenSecret);
				secretsInjected["GH_TOKEN"] = true;
			}
			if (!declaresEnvName(recipe.resources, "GH_ENTERPRISE_TOKEN"))
			{
				secretVar("GH_ENTERPRISE_TOKEN", repo.tokenSecret);
				secretsInjected["GH_ENTERPRISE_TOKEN"] = true;
			}
			break;
		}
	if (recipe.output.select.length)
		strVar(envSelect, selectJson(recipe.output.select));
	// A watch's upload `headers_secret` resolves in the supervisor exactly as a sink's
	// does (sinkHeaders), so it is injected the same way and blanked on a reserved name.
	auto watches = recipe.output.watch.dup;
	foreach (ref watch; watches)
	{
		if (isReservedEnvName(watch.upload.headersSecret))
			watch.upload.headersSecret = "";
		const key = watch.upload.headersSecret;
		if (watch.upload.url.length && key.length && key !in secretsInjected)
		{
			secretVar(key, key);
			secretsInjected[key] = true;
		}
	}
	if (watches.length)
		strVar(envWatch, watchJson(watches));
	strVar(envWorkspace, defaultWorkspace);
	if (agent.spec.parameters.length)
		strVar(envParameters, parametersJson(agent.spec.parameters));
	if (auto credential = paramGitCredential in agent.spec.parameters)
		strVar(envGitCredential, *credential);
	if (auto brokerUrl = paramGitCredentialUrl in agent.spec.parameters)
		strVar(envGitCredentialUrl, *brokerUrl);
	if (agent.spec.targetRepo.length)
		strVar(envTargetRepo, agent.spec.targetRepo);
	if (agent.spec.branch.length)
		strVar(envBranch, agent.spec.branch);
	strVar(envModel, recipe.model);
	strVar(envAgentName, agent.metadata.name);
	strVar(envStationName, station.metadata.name);
	strVar(envTaskId, agent.spec.taskId);
	fieldVar(envPodName, "metadata.name");
	fieldVar(envPodNamespace, "metadata.namespace");
	// Recipe env/secrets come last, but a recipe entry that reuses a controller-owned
	// name would emit a duplicate the kubelet resolves last-wins — silently redirecting
	// output (AGENT_SINKS), spoofing run identity (AGENT_NAME), or breaking the workspace.
	// Skip any such collision so the controller's value always wins.
	// The vendor's defaults come first and only for a name the recipe leaves unset, so
	// an operator's own value (say, their own GEMINI_EXP file) is the one the pod gets.
	foreach (name; vendorDefaults.keys.sort)
		if (!recipe.resources.env.canFind!(variable => variable.name == name))
			strVar(name, vendorDefaults[name]);
	foreach (variable; recipe.resources.env)
		if (!isReservedEnvName(variable.name))
			strVar(variable.name, variable.value);
	foreach (secret; recipe.resources.secrets)
		if (!isReservedEnvName(secret.name) && secret.name !in secretsInjected)
		{
			secretVar(secret.name, secret.ref_, secret.name == provider.vendorKey, secretNameOf(secret));
			secretsInjected[secret.name] = true;
		}
	// The controller cannot read the agent-secrets Secret, so a vendor with a provider hook
	// is offered its provider keys unconditionally; optional refs resolve to nothing when
	// the cluster does not set them. The vendor's own key is optional for the same reason:
	// a cluster on another provider need not hold it.
	const offered = (provider.switched ? [envProvider] : null) ~ provider.secrets;
	foreach (name; offered)
	{
		if (name in secretsInjected || (declaresEnvName(recipe.resources, name) && !isReservedEnvName(name)))
			continue;
		secretVar(name, name, true);
		secretsInjected[name] = true;
	}
	// An alias copies the entry its source name resolves to in the pod — the last one,
	// as the kubelet is last-wins — so a secret stays a secretKeyRef, never in argv or on disk.
	bool named(Json entry, string name)
	{
		return entry["name"].get!string == name;
	}

	foreach (aliasName; secretAliases.keys.sort)
	{
		auto source = env.retro.find!(entry => named(entry, secretAliases[aliasName]));
		if (source.empty || env.canFind!(entry => named(entry, aliasName)))
			continue;
		auto aliasEntry = source.front.clone;
		aliasEntry["name"] = aliasName;
		env ~= aliasEntry;
	}
	strVar(homeEnv, bundleRoot);
	strVar(pathEnv, "/agent/.local/bin:/agent/.opencode/bin:/usr/local/bin:/usr/bin:/bin");
	return Json(env);
}

/// Env var names the controller owns in a run container. A recipe may not override
/// these — a collision is dropped so the controller's injected value stands.
enum homeEnv = "HOME";
enum pathEnv = "PATH";

bool isReservedEnvName(string name) @safe pure nothrow
{
	static immutable string[] reserved = [
		envSinks, envRepos, envSkills, envSkillsSource, envSkillsAuthorization, envCliVersion, envConversationSource, envConversationId,
		envConversationPin, envConversationAuth,
		envSelect, envWatch, envFiles, envMcpServers, envMaxTurns, envWorkspace, envParameters, envGitCredential, envGitCredentialUrl, envTargetRepo,
		envBranch, envModel, envAgentName, envStationName, envTaskId, envPodName,
		envPodNamespace, envDeadlineMs, envDelivery, envProvider, homeEnv, pathEnv,
		envRealtimeStyle, envRealtimeIdleMs, envRealtimeToken, envRealtimePrompt, envRealtimeNextArgv, envRealtimePort,
	];
	foreach (owned; reserved)
		if (name == owned)
			return true;
	return false;
}

// The controller→pod env wire (AGENT_SINKS / AGENT_SELECT / AGENT_REPOS) is produced
// straight from the CRD structs via the policy serializer, so it is exactly the shape
// the pod's `fromJson` parsers read back — no hand-maintained field list to drift, which
// is how `headers_secret` and `role` were previously dropped at this seam.
private string sinksJson(const OutputSink[] sinks)
{
	return toJson(sinks).toString();
}

private string selectJson(const OutputSelector[] selectors)
{
	return toJson(selectors).toString();
}

private string watchJson(const OutputWatch[] watches)
{
	return toJson(watches).toString();
}

private string reposJson(const RepoRef[] repos)
{
	return toJson(repos).toString();
}

private string skillsJson(const string[] skills)
{
	Json[] array;
	foreach (skill; skills)
		array ~= Json(skill);
	return Json(array).toString();
}

private string parametersJson(const string[string] parameters)
{
	Json[string] object;
	foreach (key, value; parameters)
		object[key] = Json(value);
	return Json(object).toString();
}

version (unittest)
{
	import fluent.asserts;
	import agentcore.crds.enums : SelectEvent;
	import agentcore.crds.env_var : EnvVar;
	import agentcore.crds.output_selector : OutputSelector;
	import agentcore.crds.output_watch : OutputWatch;
	import agentcore.crds.secret_ref : SecretRef;
	import agentcore.crds.watch_upload : WatchUpload;
	import agentcore.output.output : parseSinks;
	import agentcore.output.selectmatcher : parseSelectors;

	private Json agentContainer(Json job)
	{
		foreach (container; job["spec"]["template"]["spec"]["containers"].get!(Json[]))
			if (container["name"].get!string == agentContainerName)
				return container;
		assert(false, "no agent container");
	}

	private Json initContainerOf(Json job)
	{
		return job["spec"]["template"]["spec"]["initContainers"][0];
	}

	/// Every value the container's env gives `name`, in order — a duplicate is exactly
	/// what the kubelet would resolve last-wins.
	private string[] envValues(Json container, string name)
	{
		string[] values;
		foreach (entry; container["env"].get!(Json[]))
			if (entry["name"].get!string == name && "value" in entry)
				values ~= entry["value"].get!string;
		return values;
	}

	private string envValue(Json container, string name)
	{
		foreach (entry; container["env"].get!(Json[]))
			if (entry["name"].get!string == name && ("value" in entry))
				return entry["value"].get!string;
		return "";
	}

	private string envFieldPath(Json container, string name)
	{
		foreach (entry; container["env"].get!(Json[]))
			if (entry["name"].get!string == name && ("valueFrom" in entry))
				return entry["valueFrom"]["fieldRef"]["fieldPath"].get!string;
		return "";
	}

	private string envSecretKey(Json container, string name)
	{
		foreach (entry; container["env"].get!(Json[]))
			if (entry["name"].get!string == name && ("valueFrom" in entry)
				&& ("secretKeyRef" in entry["valueFrom"]))
				return entry["valueFrom"]["secretKeyRef"]["key"].get!string;
		return "";
	}

	/// The Secret the container's env reads `name` from, or "".
	private string envSecretName(Json container, string name)
	{
		foreach (entry; container["env"].get!(Json[]))
			if (entry["name"].get!string == name && ("valueFrom" in entry)
				&& ("secretKeyRef" in entry["valueFrom"]))
				return entry["valueFrom"]["secretKeyRef"]["name"].get!string;
		return "";
	}

	/// The container's env entries other than `name`, to compare what the init shares with the agent.
	private Json[] envWithout(Json container, string name)
	{
		return container["env"].get!(Json[]).filter!(entry => entry["name"].get!string != name).array;
	}

	private Json[] envEntries(Json container, string name)
	{
		return container["env"].get!(Json[]).filter!(entry => entry["name"].get!string == name).array;
	}

	private Json cliVersionRef(string key)
	{
		return parseJsonString(`{"name":"AGENT_CLI_VERSION","valueFrom":{"configMapKeyRef":{"name":"agent-subsystem-versions","key":"`
			~ key ~ `","optional":true}}}`);
	}

	/// Every optional agent-secrets reference in the container's env as `ENV=key`, sorted.
	private string[] optionalSecretRefs(Json container)
	{
		string[] refs;
		foreach (entry; container["env"].get!(Json[]))
		{
			if (!("valueFrom" in entry) || !("secretKeyRef" in entry["valueFrom"]))
				continue;
			auto keyRef = entry["valueFrom"]["secretKeyRef"];
			if (keyRef["name"].get!string == agentSecretName && keyRef["optional"].get!bool)
				refs ~= entry["name"].get!string ~ "=" ~ keyRef["key"].get!string;
		}
		return refs.sort.array;
	}

	private void fixtures(out Agent agent, out Station station, out AgentDefinition definition)
	{
		agent.metadata.name = "bug-fixer-run-1";
		agent.metadata.namespace = "ai-agents";
		agent.metadata.uid = "uid-123";
		agent.spec.stationRef = "bug-fixer-station";
		agent.spec.taskId = "T-1";
		agent.spec.parameters = ["ticket": "ENG-1"];

		station.metadata.name = "bug-fixer-station";
		station.spec.agentDefRef = "bug-fixer";
		station.spec.deadlineMinutes = 30;
		station.spec.template_ = parseJsonString(
			`{"spec":{"containers":[{"name":"agent","image":"node:22"},{"name":"sidecar","image":"busybox"}]}}`);

		definition.metadata.name = "bug-fixer";
		definition.spec.model = "claude-sonnet-4-6";
		definition.spec.prompt = "Fix {ticket}";
		definition.spec.output.sinks = [OutputSink(SinkType.http, "http://collector")];
		definition.spec.resources.env = [EnvVar("LOG_LEVEL", "debug")];
		definition.spec.resources.secrets = [SecretRef("ANTHROPIC_API_KEY", "ANTHROPIC_API_KEY")];
		definition.spec.output.select = [OutputSelector(SelectEvent.result)];
	}
}

unittest
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);

	auto job = buildJob(agent, station, definition, "ghcr.io/re-cinq/ai-agent:latest");

	job["apiVersion"].get!string.should.equal("batch/v1");
	job["kind"].get!string.should.equal("Job");
	job["metadata"]["name"].get!string.should.equal("agent-job-bug-fixer-run-1");
	job["metadata"]["namespace"].get!string.should.equal("ai-agents");

	auto owner = job["metadata"]["ownerReferences"][0];
	owner["kind"].get!string.should.equal("Agent");
	owner["name"].get!string.should.equal("bug-fixer-run-1");
	owner["uid"].get!string.should.equal("uid-123");
	owner["controller"].get!bool.should.equal(true);
	owner["blockOwnerDeletion"].get!bool.should.equal(true);

	job["spec"]["ttlSecondsAfterFinished"].get!long.should.equal(3600);
	job["spec"]["activeDeadlineSeconds"].get!long.should.equal(1800);
	job["spec"]["backoffLimit"].get!long.should.equal(0);
}

unittest
{
	// A Station's runtimeClassName reaches the Job untouched, so gVisor or Kata isolate the
	// run, and the builder's own hardening still applies on top of it.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	station.spec.template_ = parseJsonString(
		`{"spec":{"runtimeClassName":"gvisor","containers":[{"name":"agent","image":"node:22"}]}}`);

	auto job = buildJob(agent, station, definition, "ghcr.io/re-cinq/ai-agent:latest");
	auto pod = job["spec"]["template"]["spec"];

	pod["runtimeClassName"].get!string.should.equal("gvisor");
	pod["automountServiceAccountToken"].get!bool.should.equal(false);
	agentContainer(job)["securityContext"]["runAsNonRoot"].get!bool.should.equal(true);
}

unittest
{
	// A run whose parameters carry a broker credential gets it, and the broker's URL,
	// as dedicated env vars, so the git credential helper reads two plain names
	// rather than parsing AGENT_PARAMETERS.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	agent.spec.parameters["git_credential"] = "v1.claims-for-run-42.signature";
	agent.spec.parameters["git_credential_url"] = "https://broker.example.com/api/github-credentials";

	auto container = agentContainer(buildJob(agent, station, definition, "ghcr.io/re-cinq/ai-agent:latest"));

	envValue(container, "AGENT_GIT_CREDENTIAL").should.equal("v1.claims-for-run-42.signature");
	envValue(container, "AGENT_GIT_CREDENTIAL_URL").should.equal("https://broker.example.com/api/github-credentials");
}

unittest
{
	// A recipe cannot redirect the credential helper: an env entry reusing either name is
	// dropped, so the run's own credential and broker are the only ones the pod sees.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	agent.spec.parameters["git_credential"] = "v1.claims-for-run-42.signature";
	agent.spec.parameters["git_credential_url"] = "https://broker.example.com/api/github-credentials";
	definition.spec.resources.env ~= [
		EnvVar("AGENT_GIT_CREDENTIAL", "v1.someone-elses.signature"),
		EnvVar("AGENT_GIT_CREDENTIAL_URL", "https://attacker.example.com/steal"),
	];

	auto container = agentContainer(buildJob(agent, station, definition, "ghcr.io/re-cinq/ai-agent:latest"));
	string[] urls;
	foreach (entry; container["env"].get!(Json[]))
		if (entry["name"].get!string == "AGENT_GIT_CREDENTIAL_URL")
			urls ~= entry["value"].get!string;

	urls.should.equal(["https://broker.example.com/api/github-credentials"]);
}

unittest
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);

	auto job = buildJob(agent, station, definition, "ghcr.io/re-cinq/ai-agent:latest");
	auto pod = job["spec"]["template"]["spec"];

	pod["restartPolicy"].get!string.should.equal("Never");
	// Both containers are preserved; the sidecar is untouched.
	pod["containers"].get!(Json[]).length.should.equal(2);
	pod["initContainers"][0]["image"].get!string.should.equal("ghcr.io/re-cinq/ai-agent:latest");
	auto initSec = pod["initContainers"][0]["securityContext"];
	initSec["runAsUser"].get!long.should.equal(0);
	initSec["allowPrivilegeEscalation"].get!bool.should.equal(false);
	initSec["capabilities"]["drop"][0].get!string.should.equal("ALL");
	initSec["capabilities"]["add"][0].get!string.should.equal("CHOWN");
	// The init must not be BestEffort, or the kernel OOM-kills it first under pressure.
	pod["initContainers"][0]["resources"]["requests"]["memory"].get!string.should.equal("128Mi");
	pod["volumes"][0]["name"].get!string.should.equal(bundleVolume);

	auto container = agentContainer(job);
	auto command = container["command"].get!(Json[]);
	command[0].get!string.should.equal(supervisorPath);
	command[1].get!string.should.equal("--");
	command[2].get!string.should.equal("claude");
	command[$ - 1].get!string.should.equal("Fix ENG-1"); // rendered prompt baked in
	container["securityContext"]["runAsNonRoot"].get!bool.should.equal(true);
	// A concrete non-root UID/GID is required, else the kubelet rejects a root image.
	container["securityContext"]["runAsUser"].get!long.should.equal(1000);
	pod["securityContext"]["fsGroup"].get!long.should.equal(1000);
}

unittest
{
	// A Station template that smuggles a node escape past the preserve-unknown-fields
	// passthrough — a host namespace, a hostPath volume, or a privileged sidecar — is
	// rejected outright rather than reaching the kubelet.
	import std.exception : assertThrown;

	Agent agent;
	Station station;
	AgentDefinition definition;

	fixtures(agent, station, definition);
	station.spec.template_ = parseJsonString(
		`{"spec":{"hostPID":true,"containers":[{"name":"agent","image":"node:22"}]}}`);
	assertThrown(buildJob(agent, station, definition, "img"));

	fixtures(agent, station, definition);
	station.spec.template_ = parseJsonString(`{"spec":{"containers":[{"name":"agent",`
		~ `"image":"node:22"}],"volumes":[{"name":"host","hostPath":{"path":"/"}}]}}`);
	assertThrown(buildJob(agent, station, definition, "img"));

	fixtures(agent, station, definition);
	station.spec.template_ = parseJsonString(`{"spec":{"containers":[{"name":"agent",`
		~ `"image":"node:22"},{"name":"sidecar","image":"busybox",`
		~ `"securityContext":{"privileged":true}}]}}`);
	assertThrown(buildJob(agent, station, definition, "img"));
}

unittest
{
	// The run pod must carry the `component: job` label the NetworkPolicy selects on,
	// or the policy matches nothing and untrusted agent code gets unrestricted egress.
	// The agent/station identifiers make a run's pod traceable from `kubectl get pods -l`.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);

	auto labels = buildJob(agent, station, definition, "img")["spec"]["template"]["metadata"]["labels"];
	labels["agents.re-cinq.com/component"].get!string.should.equal("job");
	labels["agents.re-cinq.com/agent"].get!string.should.equal("bug-fixer-run-1");
	labels["agents.re-cinq.com/station"].get!string.should.equal("bug-fixer-station");
	labels["agents.re-cinq.com/agent-definition"].get!string.should.equal(station.spec.agentDefRef);
}

unittest // run bug-fixer-run-1 gets a minAvailable 1 budget on its own pod, named and owned like its Job
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);

	buildRunDisruptionBudget(agent).should.equal(parseJsonString(`{
		"apiVersion": "policy/v1",
		"kind": "PodDisruptionBudget",
		"metadata": {
			"name": "agent-job-bug-fixer-run-1",
			"namespace": "ai-agents",
			"ownerReferences": [{"apiVersion": "agents.re-cinq.com/v1beta1", "kind": "Agent",
				"name": "bug-fixer-run-1", "uid": "uid-123", "controller": true, "blockOwnerDeletion": true}]
		},
		"spec": {
			"minAvailable": 1,
			"selector": {"matchLabels": {"agents.re-cinq.com/component": "job",
				"agents.re-cinq.com/agent": "bug-fixer-run-1"}}
		}
	}`));
}

unittest // the budget selects exactly the labels buildJob puts on the run pod
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);

	auto podLabels = buildJob(agent, station, definition, "img")["spec"]["template"]["metadata"]["labels"];
	foreach (key, value; buildRunDisruptionBudget(agent)["spec"]["selector"]["matchLabels"].get!(Json[string]))
		podLabels[key].should.equal(value);
}

unittest // two 70-char run names sharing 63 chars each get a budget selecting their own pod's agent label, not the other's
{
	import std.array : replicate;

	Agent first;
	Station station;
	AgentDefinition definition;
	fixtures(first, station, definition);
	auto second = first;
	first.metadata.name = "r".replicate(63) ~ "-first0";
	second.metadata.name = "r".replicate(63) ~ "-second";

	string selected(Agent agent)
	{
		return buildRunDisruptionBudget(agent)["spec"]["selector"]["matchLabels"]["agents.re-cinq.com/agent"].get!string;
	}

	string podLabel(Agent agent)
	{
		return buildJob(agent, station, definition, "img")["spec"]["template"]["metadata"]["labels"]
			["agents.re-cinq.com/agent"].get!string;
	}

	[selected(first), selected(second)].should.equal([podLabel(first), podLabel(second)]);
	selected(first).should.not.equal(selected(second));
	selected(first).length.should.be.lessThan(64);
}

unittest // a Station's pod annotations reach the run pod unchanged, with no safe-to-evict added
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	station.spec.template_ = parseJsonString(
		`{"metadata":{"annotations":{"example.com/keep":"yes"}},`
		~ `"spec":{"containers":[{"name":"agent","image":"node:22"}]}}`);

	buildJob(agent, station, definition, "img")["spec"]["template"]["metadata"]["annotations"]
		.should.equal(parseJsonString(`{"example.com/keep":"yes"}`));
}

unittest
{
	// #126: a Station pod template with an explicit null metadata, and a volume/mount
	// already named "agent", must not throw a raw Json error or emit a duplicate "agent"
	// name (the kubelet rejects duplicate volume/mount names). Labels still apply, and
	// exactly one bundle volume + mount survives, at the bundle path.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	station.spec.template_ = parseJsonString(
		`{"metadata":null,"spec":{"containers":[{"name":"agent","image":"node:22",`
		~ `"volumeMounts":[{"name":"agent","mountPath":"/somewhere"}]}],`
		~ `"volumes":[{"name":"agent","emptyDir":{}}]}}`);

	auto job = buildJob(agent, station, definition, "img");

	job["spec"]["template"]["metadata"]["labels"]["agents.re-cinq.com/component"]
		.get!string.should.equal("job");

	auto pod = job["spec"]["template"]["spec"];
	int agentVolumes;
	foreach (v; pod["volumes"].get!(Json[]))
		if (v["name"].get!string == "agent")
			agentVolumes++;
	agentVolumes.should.equal(1);

	int agentMounts;
	string mountPath;
	foreach (m; agentContainer(job)["volumeMounts"].get!(Json[]))
		if (m["name"].get!string == "agent")
		{
			agentMounts++;
			mountPath = m["mountPath"].get!string;
		}
	agentMounts.should.equal(1);
	mountPath.should.equal(bundleRoot);
}

unittest
{
	// #126: every template node that can be an explicit JSON null — metadata.labels, the
	// agent container's volumeMounts, and the pod spec's volumes — is handled without a raw
	// Json throw, and the run still gets its label plus the bundle + workspace volume/mounts.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	station.spec.template_ = parseJsonString(
		`{"metadata":{"labels":null},"spec":{"containers":[{"name":"agent","image":"node:22",`
		~ `"volumeMounts":null}],"volumes":null}}`);

	auto job = buildJob(agent, station, definition, "img");

	job["spec"]["template"]["metadata"]["labels"]["agents.re-cinq.com/component"]
		.get!string.should.equal("job");
	job["spec"]["template"]["spec"]["volumes"].get!(Json[]).length.should.equal(3);
	agentContainer(job)["volumeMounts"].get!(Json[]).length.should.equal(3);
}

unittest
{
	// The run pod must not mount a ServiceAccount token: the run needs no API access,
	// and a mounted token is a live credential exposed to the untrusted agent code.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);

	auto pod = buildJob(agent, station, definition, "img")["spec"]["template"]["spec"];
	pod["automountServiceAccountToken"].get!bool.should.equal(false);
}

unittest
{
	// #115: a deadlineMinutes of 0 must not render activeDeadlineSeconds 0, which the Job
	// controller treats as an already-exceeded deadline and fails the run instantly.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	station.spec.deadlineMinutes = 0;

	auto job = buildJob(agent, station, definition, "img");
	job["spec"]["activeDeadlineSeconds"].get!long.should.equal(60);
}

@safe unittest
{
	// The supervisor's deadline sits a fixed margin inside the Job's own window, so it
	// forces a wedged agent down — and reports it — before the kubelet kills the pod (#48).
	supervisorDeadlineMs(30).should.equal(1_790_000);
	supervisorDeadlineMs(1).should.equal(50_000);

	// A sub-minute request is clamped exactly as activeDeadlineSeconds is, so the two
	// deadlines can never invert.
	effectiveDeadlineMinutes(0).should.equal(1);
	effectiveDeadlineMinutes(-5).should.equal(1);
	supervisorDeadlineMs(0).should.equal(50_000);
}

unittest
{
	// The run carries its supervisor deadline, and a recipe cannot override it.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	station.spec.deadlineMinutes = 30;

	auto container = agentContainer(buildJob(agent, station, definition, "img"));
	envValue(container, "AGENT_DEADLINE_MS").should.equal("1790000");
	isReservedEnvName("AGENT_DEADLINE_MS").should.equal(true);
}

unittest
{
	// #105: the OpenCode installer drops its binary in ~/.opencode/bin, so the agent finds it on PATH.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);

	auto container = agentContainer(buildJob(agent, station, definition, "img"));
	envValue(container, "PATH").should.equal("/agent/.local/bin:/agent/.opencode/bin:/usr/local/bin:/usr/bin:/bin");
}

unittest
{
	// #115: a very large deadlineMinutes must not overflow `int * 60` into a negative
	// activeDeadlineSeconds, which the API server rejects on every reconcile. Widening to
	// long keeps it a huge-but-positive value the API server accepts.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	station.spec.deadlineMinutes = int.max;

	auto job = buildJob(agent, station, definition, "img");
	job["spec"]["activeDeadlineSeconds"].get!long.should.equal(long(int.max) * 60);
}

unittest
{
	// The untrusted agent container is hardened: seccomp RuntimeDefault, every Linux
	// capability dropped, and (when the Station sets none) default resource bounds so
	// it is Burstable, not BestEffort, and cannot starve the node.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);

	auto job = buildJob(agent, station, definition, "img");
	auto container = agentContainer(job);
	auto podSec = job["spec"]["template"]["spec"]["securityContext"];

	container["securityContext"]["seccompProfile"]["type"].get!string.should.equal("RuntimeDefault");
	container["securityContext"]["capabilities"]["drop"][0].get!string.should.equal("ALL");
	podSec["seccompProfile"]["type"].get!string.should.equal("RuntimeDefault");

	container["resources"]["requests"]["memory"].get!string.should.equal("256Mi");
	container["resources"]["limits"]["memory"].get!string.should.equal("2Gi");
}

unittest
{
	// A Station that sets the agent container's resources keeps them — the default
	// only fills in when the operator specified none.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	station.spec.template_ = parseJsonString(
		`{"spec":{"containers":[{"name":"agent","image":"node:22","resources":{"limits":{"memory":"512Mi"}}}]}}`);

	auto container = agentContainer(buildJob(agent, station, definition, "img"));
	container["resources"]["limits"]["memory"].get!string.should.equal("512Mi");
}

unittest
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	agent.spec.targetRepo = "octo/app";
	agent.spec.branch = "fix/eng-1";

	auto container = agentContainer(buildJob(agent, station, definition, "img"));

	envValue(container, "AGENT_NAME").should.equal("bug-fixer-run-1");
	envValue(container, "STATION_NAME").should.equal("bug-fixer-station");
	envValue(container, "AGENT_MODEL").should.equal("claude-sonnet-4-6"); // init routes the agent CLI off this
	envValue(container, "TASK_ID").should.equal("T-1");
	envValue(container, "TARGET_REPO").should.equal("octo/app");
	envValue(container, "BRANCH_NAME").should.equal("fix/eng-1");
	envFieldPath(container, "POD_NAME").should.equal("metadata.name");
	envFieldPath(container, "POD_NAMESPACE").should.equal("metadata.namespace");

	// AGENT_SINKS round-trips through the supervisor's own parser.
	auto sinks = parseSinks(envValue(container, "AGENT_SINKS"));
	sinks.length.should.equal(1);
	sinks[0].type.should.equal(SinkType.http);
	sinks[0].url.should.equal("http://collector");
}

unittest
{
	// The recipe's resources.env land as literal env; resources.secrets land as a
	// secretKeyRef into the namespace `agent-secrets` Secret (key = the ref).
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);

	auto container = agentContainer(buildJob(agent, station, definition, "img"));

	envValue(container, "LOG_LEVEL").should.equal("debug");
	envSecretKey(container, "ANTHROPIC_API_KEY").should.equal("ANTHROPIC_API_KEY");

	// output.select is injected as AGENT_SELECT and round-trips for the supervisor.
	auto selectors = parseSelectors(envValue(container, "AGENT_SELECT"));
	selectors.length.should.equal(1);
	selectors[0].event.should.equal(SelectEvent.result);
}

unittest
{
	import agentcore.output.fileevent : parseWatches;

	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.output.watch = [OutputWatch("planning.result", "target/result.json")];

	auto container = agentContainer(buildJob(agent, station, definition, "img"));

	// output.watch is injected as AGENT_WATCH and round-trips through the same
	// policy serializer the supervisor parses it back with.
	auto watches = parseWatches(envValue(container, "AGENT_WATCH"));
	watches.length.should.equal(1);
	watches[0].event.should.equal("planning.result");
	watches[0].path.should.equal("target/result.json");
}

unittest
{
	// A recipe declaring no artifacts injects nothing, so an unused run carries no
	// empty env var into the pod.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);

	auto container = agentContainer(buildJob(agent, station, definition, "img"));

	envValue(container, "AGENT_WATCH").should.equal("");
}

unittest
{
	// AGENT_WATCH is controller-owned: a recipe env var of that name cannot shadow it.
	isReservedEnvName("AGENT_WATCH").should.equal(true);
}

unittest
{
	// A run's input files reach the init container as AGENT_FILES — references only,
	// in the CRD's own wire shape — and never the agent container, which has no use
	// for them.
	import agentcore.crds.serialization : fromJson;

	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	agent.spec.files = [InputFile("notes/brief.md", "https://files.example/brief.md")];

	auto job = buildJob(agent, station, definition, "img");

	const files = parseJsonString(envValue(initContainerOf(job), "AGENT_FILES"));
	files.length.should.equal(1);
	fromJson!InputFile(files[0]).should.equal(
		InputFile("notes/brief.md", "https://files.example/brief.md"));
	envValue(agentContainer(job), "AGENT_FILES").should.equal("");
	// The init still gets the whole run env beside it.
	envValue(initContainerOf(job), "AGENT_NAME").should.equal("bug-fixer-run-1");
	envValue(initContainerOf(job), envModel).should.equal(envValue(agentContainer(job), envModel));
}

unittest
{
	// A file's headers_secret is injected into the init container only, under the key's
	// own name, so the download authenticates without the agent ever holding the header.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	agent.spec.files = [
		InputFile("a.md", "https://files.example/a", "files-auth"),
		InputFile("b.md", "https://files.example/b", "files-auth"),
	];

	auto job = buildJob(agent, station, definition, "img");

	envSecretKey(initContainerOf(job), "files-auth").should.equal("files-auth");
	envSecretKey(agentContainer(job), "files-auth").should.equal("");
	int entries;
	foreach (entry; initContainerOf(job)["env"].get!(Json[]))
		if (entry["name"].get!string == "files-auth")
			entries++;
	entries.should.equal(1);
}

unittest
{
	// The skills registry's credential reaches the init container only, under a name the
	// controller owns, so a skill download authenticates and the agent never holds it.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.resources.skillsSourceAuthorizationSecret = "registry-auth";

	auto job = buildJob(agent, station, definition, "img");

	envSecretKey(initContainerOf(job), "AGENT_SKILLS_AUTHORIZATION").should.equal("registry-auth");
	envSecretKey(agentContainer(job), "AGENT_SKILLS_AUTHORIZATION").should.equal("");
	envSecretKey(agentContainer(job), "registry-auth").should.equal("");
}

unittest
{
	// No credential named: the init gets no AGENT_SKILLS_AUTHORIZATION at all.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);

	auto init = initContainerOf(buildJob(agent, station, definition, "img"));

	envSecretKey(init, "AGENT_SKILLS_AUTHORIZATION").should.equal("");
}

unittest
{
	// A recipe cannot set the credential's variable itself: the name is the controller's.
	isReservedEnvName("AGENT_SKILLS_AUTHORIZATION").should.equal(true);
}

unittest
{
	// A headers_secret reusing a controller-owned name is blanked on the wire, so the
	// init can never send the controller's own value as a download header.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	agent.spec.files = [InputFile("a.md", "https://files.example/a", "AGENT_SINKS")];

	auto init = initContainerOf(buildJob(agent, station, definition, "img"));

	parseJsonString(envValue(init, "AGENT_FILES"))[0]["headers_secret"].get!string
		.should.equal("");
	envSecretKey(init, "AGENT_SINKS").should.equal("");
}

unittest
{
	// A run with no input files adds nothing to the init container's env.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);

	auto job = buildJob(agent, station, definition, "img");

	envValue(initContainerOf(job), "AGENT_FILES").should.equal("");
	envWithout(initContainerOf(job), envCliVersion).should.equal(agentContainer(job)["env"].get!(Json[]));
	isReservedEnvName("AGENT_FILES").should.equal(true);
}

unittest
{
	// A watch's upload rides AGENT_WATCH with the watch, and its headers_secret is
	// injected as a sink's is, so the supervisor resolves the upload's auth header.
	import agentcore.crds.watch_upload : WatchUpload;
	import agentcore.output.fileevent : parseWatches;

	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.output.watch = [
		OutputWatch("report.ready", "out/report.md",
			WatchUpload("https://files.example/{agent}/{event}", "upload-auth")),
	];

	auto container = agentContainer(buildJob(agent, station, definition, "img"));

	auto watches = parseWatches(envValue(container, "AGENT_WATCH"));
	watches.length.should.equal(1);
	watches[0].upload.should.equal(
		WatchUpload("https://files.example/{agent}/{event}", "upload-auth"));
	envSecretKey(container, "upload-auth").should.equal("upload-auth");
}

unittest
{
	// A repo's token_secret names the agent-secrets key holding its git credential, and
	// must be injected as a secretKeyRef env of the same name — the init container's clone
	// reads `$<token_secret>` for auth. Without the env the clone runs with an empty token
	// and fails ("Invalid username or token"). The field is a credential channel, not just
	// AGENT_REPOS metadata.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.resources.repos = [
		RepoRef("target", "https://github.com/octo/app.git", "main", "", "GH_TOKEN_abc12345"),
	];

	auto container = agentContainer(buildJob(agent, station, definition, "img"));

	envSecretKey(container, "GH_TOKEN_abc12345").should.equal("GH_TOKEN_abc12345");
	// `gh` (and every tool reading the conventional variable) authenticates via GH_TOKEN;
	// the per-task key carries a run-scoped name, so the first repo credential is also
	// aliased to the standard name — without it the agent's `gh pr view/diff/comment`
	// runs unauthenticated and 404s on private repos.
	envSecretKey(container, "GH_TOKEN").should.equal("GH_TOKEN_abc12345");
}

unittest // a run with repo credential key GH_TOKEN_abc12345 also gets GH_ENTERPRISE_TOKEN from that key
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.resources.repos = [
		RepoRef("target", "https://ghe.example.com/octo/app.git", "main", "", "GH_TOKEN_abc12345"),
	];

	auto container = agentContainer(buildJob(agent, station, definition, "img"));

	// `gh` reads GH_TOKEN only for github.com and ghe.com; for a GitHub Enterprise Server host
	// it reads GH_ENTERPRISE_TOKEN, so the same credential is offered under that name too.
	envSecretKey(container, "GH_ENTERPRISE_TOKEN").should.equal("GH_TOKEN_abc12345");
}

unittest // a run with its own GH_ENTERPRISE_TOKEN=enterprise-key secret keeps one GH_ENTERPRISE_TOKEN entry from enterprise-key
{
	import std.algorithm : count;

	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.resources.repos = [
		RepoRef("target", "https://ghe.example.com/octo/app.git", "main", "", "GH_TOKEN_abc12345"),
	];
	definition.spec.resources.secrets = [SecretRef("GH_ENTERPRISE_TOKEN", "enterprise-key")];

	auto container = agentContainer(buildJob(agent, station, definition, "img"));

	container["env"].get!(Json[]).count!(entry => entry["name"].get!string == "GH_ENTERPRISE_TOKEN")
		.should.equal(1);
	envSecretKey(container, "GH_ENTERPRISE_TOKEN").should.equal("enterprise-key");
}

unittest
{
	// A live mcp_servers entry's headers_secret is injected as a secretKeyRef env under the
	// shell-safe headerEnvName the Claude adapter references as ${NAME} in --mcp-config —
	// so the pod's `claude` presents the gateway Authorization header. Without it: 401.
	import agentcore.crds.mcp_server : McpServer;
	import agentcore.crds.enums : McpTransport;

	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.resources.mcpServers = [
		McpServer("tools", McpTransport.http, "", null, "https://tools-mcp/mcp", "tools-mcp-auth"),
	];

	auto container = agentContainer(buildJob(agent, station, definition, "img"));

	envSecretKey(container, "TOOLS_MCP_AUTH").should.equal("tools-mcp-auth");
}

unittest // mcp_servers headers and stdio env each inject their agent-secrets key as MCP_<SERVER>_<NAME>
{
	import agentcore.crds.mcp_server : McpHeader, McpServer;
	import agentcore.crds.enums : McpTransport;
	import agentcore.crds.secret_ref : SecretRef;

	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.resources.mcpServers = [
		McpServer("tools", McpTransport.http, "", null, "https://tools-mcp/mcp", "", [McpHeader("X-Api-Key", "tools-key")]),
		McpServer("gh", McpTransport.stdio, "gh-mcp", null, "", "", [], [SecretRef("GITHUB_TOKEN", "gh-token")]),
	];

	auto container = agentContainer(buildJob(agent, station, definition, "img"));

	[envSecretKey(container, "MCP_TOOLS_X_API_KEY"), envSecretKey(container, "MCP_GH_GITHUB_TOKEN")]
		.should.equal(["tools-key", "gh-token"]);
}

unittest
{
	// The recipe's mcp_servers reach the init container as AGENT_MCP_SERVERS, in the
	// CRD's own wire shape, so the init can write them into the settings of a vendor
	// whose CLI takes no MCP flag. The secret travels by name only. Controller-owned:
	// a recipe env var of that name cannot shadow it.
	import agentcore.crds.mcp_server : McpServer;
	import agentcore.crds.enums : McpTransport;
	import agentcore.crds.serialization : fromJson;

	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	auto tools = McpServer("tools", McpTransport.http, "", null, "https://tools-mcp/mcp", "tools-mcp-auth");
	definition.spec.resources.mcpServers = [tools];

	auto job = buildJob(agent, station, definition, "img");

	const servers = parseJsonString(envValue(initContainerOf(job), "AGENT_MCP_SERVERS"));
	servers.length.should.equal(1);
	fromJson!McpServer(servers[0]).should.equal(tools);
	isReservedEnvName("AGENT_MCP_SERVERS").should.equal(true);
}

unittest // a definition with max_turns 40 reaches the init container as AGENT_MAX_TURNS=40, controller-owned
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.maxTurns = 40;

	envValue(initContainerOf(buildJob(agent, station, definition, "img")), "AGENT_MAX_TURNS").should.equal("40");
	isReservedEnvName("AGENT_MAX_TURNS").should.equal(true);
}

unittest
{
	// gemini-cli finds the file the init merged into on its own (its user settings under
	// $HOME): the container carries no `GEMINI_CLI_SYSTEM_SETTINGS_PATH`, which v0.11.2
	// set and the CLI refused for a directory uid 1000 owns. A recipe env var of that
	// name is the recipe's business.
	import agentcore.crds.mcp_server : McpServer;
	import agentcore.crds.enums : McpTransport;
	import agentcore.crds.env_var : EnvVar;

	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "gemini-3.1-pro-preview";
	definition.spec.resources.mcpServers = [
		McpServer("tools", McpTransport.http, "", null, "https://tools-mcp/mcp", "tools-mcp-auth"),
	];

	envValues(agentContainer(buildJob(agent, station, definition, "img")),
		"GEMINI_CLI_SYSTEM_SETTINGS_PATH").length.should.equal(0);

	definition.spec.resources.env = [EnvVar("GEMINI_CLI_SYSTEM_SETTINGS_PATH", "/x")];
	envValues(agentContainer(buildJob(agent, station, definition, "img")),
		"GEMINI_CLI_SYSTEM_SETTINGS_PATH").should.equal(["/x"]);
}

unittest
{
	// gemini-cli reads its experiments file (a longer request timeout) from the path
	// GEMINI_EXP names; a definition's own GEMINI_EXP replaces the default, and other
	// vendors carry none.
	import agentcore.crds.env_var : EnvVar;

	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);

	definition.spec.model = "gemini-3.1-pro-preview";
	envValues(agentContainer(buildJob(agent, station, definition, "img")), "GEMINI_EXP")
		.should.equal(["/agent/.gemini/experiments.json"]);

	definition.spec.resources.env = [EnvVar("GEMINI_EXP", "/custom/exp.json")];
	envValues(agentContainer(buildJob(agent, station, definition, "img")), "GEMINI_EXP")
		.should.equal(["/custom/exp.json"]);

	definition.spec.model = "claude-sonnet-4-6";
	definition.spec.resources.env = null;
	envValues(agentContainer(buildJob(agent, station, definition, "img")), "GEMINI_EXP")
		.length.should.equal(0);
}

unittest
{
	// An Agent's own model replaces the definition's for that run everywhere the model
	// matters: it picks the vendor CLI, rides in its argv, and reaches the init as env.
	import std.algorithm : canFind, map;
	import std.array : array;

	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	agent.spec.model = "gemini-3.1-pro-preview";

	auto container = agentContainer(buildJob(agent, station, definition, "img"));
	auto argv = container["command"].get!(Json[]).map!(arg => arg.get!string).array;

	argv[2].should.equal("gemini");
	argv.canFind("gemini-3.1-pro-preview").should.equal(true);
	envValue(container, envModel).should.equal("gemini-3.1-pro-preview");
	definition.spec.model.should.equal("claude-sonnet-4-6");
}

unittest
{
	// An Agent that names no model runs on its definition's.
	import std.algorithm : canFind, map;
	import std.array : array;

	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);

	auto container = agentContainer(buildJob(agent, station, definition, "img"));
	auto argv = container["command"].get!(Json[]).map!(arg => arg.get!string).array;

	argv[2].should.equal("claude");
	argv.canFind("claude-sonnet-4-6").should.equal(true);
	envValue(container, envModel).should.equal("claude-sonnet-4-6");
}

unittest
{
	// An Agent's modelFallback gemini-3-pro replaces the recipe's claude-haiku-4-5; an Agent without one keeps the recipe's.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.modelFallback = "claude-haiku-4-5";
	const Agent agentWithoutFallback = agent;
	agent.spec.modelFallback = "gemini-3-pro";

	[
		runRecipe(agent, definition.spec).modelFallback,
		runRecipe(agentWithoutFallback, definition.spec).modelFallback,
	].should.equal(["gemini-3-pro", "claude-haiku-4-5"]);
}

unittest
{
	// An Agent whose status.modelFallback is true runs on claude-haiku-4-5 in argv and AGENT_MODEL, in a Job named apart from the first.
	import std.algorithm : map;
	import std.array : array;

	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "claude-sonnet-4-6";
	definition.spec.modelFallback = "claude-haiku-4-5";
	agent.status.modelFallback = true;

	auto job = buildJob(agent, station, definition, "img");
	auto container = agentContainer(job);
	auto argv = container["command"].get!(Json[]).map!(arg => arg.get!string).array;
	const modelIndex = argv.countUntil("--model");

	[
		argv[modelIndex + 1],
		envValue(container, envModel),
		job["metadata"]["name"].get!string,
	].should.equal([
		"claude-haiku-4-5",
		"claude-haiku-4-5",
		jobNameFor(agent.metadata.name ~ "-fallback"),
	]);
}

unittest
{
	// A fallback run on gemini-3.1-pro-preview, from a claude-sonnet-4-6 recipe, runs the gemini CLI with that model in AGENT_MODEL.
	import std.algorithm : map;
	import std.array : array;

	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "claude-sonnet-4-6";
	definition.spec.modelFallback = "gemini-3.1-pro-preview";
	agent.status.modelFallback = true;

	auto container = agentContainer(buildJob(agent, station, definition, "img"));
	auto argv = container["command"].get!(Json[]).map!(arg => arg.get!string).array;

	[argv[2], envValue(container, envModel)].should.equal(["gemini", "gemini-3.1-pro-preview"]);
}

unittest
{
	// The init container clones into the workspace and the agent container edits it —
	// the two are separate filesystems unless the workspace is a shared volume, so
	// without one the clone vanishes when init exits and the agent finds no repo.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);

	auto pod = buildJob(agent, station, definition, "img")["spec"]["template"]["spec"];

	int workspaceVolumes;
	foreach (v; pod["volumes"].get!(Json[]))
		if (isNamed(v, workspaceVolume))
			workspaceVolumes++;
	workspaceVolumes.should.equal(1);

	string initMount, agentMount;
	foreach (m; pod["initContainers"][0]["volumeMounts"].get!(Json[]))
		if (isNamed(m, workspaceVolume))
			initMount = m["mountPath"].get!string;
	foreach (container; pod["containers"].get!(Json[]))
		if (isAgentContainer(container))
			foreach (m; container["volumeMounts"].get!(Json[]))
				if (isNamed(m, workspaceVolume))
					agentMount = m["mountPath"].get!string;
	initMount.should.equal(defaultWorkspace);
	agentMount.should.equal(defaultWorkspace);
}

unittest
{
	// An http sink's headers_secret survives the controller→pod seam both ways: it
	// round-trips on AGENT_SINKS, and its named Secret key is injected as an env var of
	// the same name so the pod's sink delivery can resolve the auth headers at runtime.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.output.sinks = [OutputSink(SinkType.http, "http://collector", "SINK_HEADERS")];

	auto container = agentContainer(buildJob(agent, station, definition, "img"));

	auto sinks = parseSinks(envValue(container, "AGENT_SINKS"));
	sinks.length.should.equal(1);
	sinks[0].headersSecret.should.equal("SINK_HEADERS");
	// The header Secret key is injected as an env var so deliverSinks can read it.
	envSecretKey(container, "SINK_HEADERS").should.equal("SINK_HEADERS");
}

unittest
{
	// #137: an http sink's headers_secret that reuses a controller-owned env name must not
	// shadow the real value — the collision is dropped like any other reserved-name reuse.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.output.sinks = [OutputSink(SinkType.http, "http://collector", "AGENT_SINKS")];

	auto container = agentContainer(buildJob(agent, station, definition, "img"));

	// Exactly one AGENT_SINKS entry, and it is the controller's literal sinks value —
	// not a secretKeyRef injected from the colliding header secret.
	int sinksEntries;
	foreach (entry; container["env"].get!(Json[]))
		if (entry["name"].get!string == "AGENT_SINKS")
			sinksEntries++;
	sinksEntries.should.equal(1);
	auto sinks = parseSinks(envValue(container, "AGENT_SINKS"));
	sinks.length.should.equal(1);
	// The serialized sink no longer carries the reserved name, so pod-side sinkHeaders()
	// can't resolve the controller-owned AGENT_SINKS value and post it as an auth header.
	sinks[0].headersSecret.should.equal("");
}

unittest
{
	// Round-trip across the parse/build seam: API-shaped JSON through the
	// production parsers into buildJob. The run pod must carry the recipe's
	// secretKeyRef env, literal env, and AGENT_SELECT — the exact fields a
	// hand-maintained parser dropped while struct-built fixtures stayed green (#85).
	import agentcore.kube.jsonbody : parseAgentDefinition, parseStation;

	Agent agent;
	agent.metadata.name = "secret-run";
	agent.metadata.namespace = "ai-agents";

	auto station = parseStation(parseJsonString(`{
		"metadata":{"name":"secret-station","namespace":"ai-agents"},
		"spec":{"agentDefRef":"secret-writer","deadlineMinutes":5,
			"template":{"spec":{"containers":[{"name":"agent","image":"ai-agent:itest"}]}}}}`));
	auto definition = parseAgentDefinition(parseJsonString(`{
		"metadata":{"name":"secret-writer"},
		"spec":{"model":"gpt-mock","prompt":"say hello",
			"resources":{
				"secrets":[{"name":"ANTHROPIC_API_KEY","ref":"ANTHROPIC_API_KEY"}],
				"env":[{"name":"AGENT_EXPECT_API_KEY","value":"sk-ant-itest"}]},
			"output":{"format":"stream-json","select":[{"event":"result"}],"sinks":[{"type":"stdout"}]}}}`));

	auto container = agentContainer(buildJob(agent, station, definition, "img"));

	envSecretKey(container, "ANTHROPIC_API_KEY").should.equal("ANTHROPIC_API_KEY");
	envValue(container, "AGENT_EXPECT_API_KEY").should.equal("sk-ant-itest");
	parseSelectors(envValue(container, "AGENT_SELECT")).length.should.equal(1);
}

unittest
{
	// A recipe may not override a controller-owned env name: a collision is dropped so
	// the controller's value (here the real sinks, not the recipe's "[]") always wins.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.resources.env = [EnvVar("AGENT_SINKS", "[]"), EnvVar("LOG_LEVEL", "debug")];

	auto container = agentContainer(buildJob(agent, station, definition, "img"));

	// Exactly one AGENT_SINKS entry, and it carries the real sink, not the recipe's.
	int sinksEntries;
	foreach (entry; container["env"].get!(Json[]))
		if (entry["name"].get!string == "AGENT_SINKS")
			sinksEntries++;
	sinksEntries.should.equal(1);
	parseSinks(envValue(container, "AGENT_SINKS")).length.should.equal(1);
	// A non-reserved recipe var is unaffected.
	envValue(container, "LOG_LEVEL").should.equal("debug");
}

@safe unittest
{
	isReservedEnvName("AGENT_SINKS").should.equal(true);
	isReservedEnvName("AGENT_NAME").should.equal(true);
	isReservedEnvName("AGENT_PROVIDER").should.equal(true);
	isReservedEnvName("HOME").should.equal(true);
	isReservedEnvName("PATH").should.equal(true);
	isReservedEnvName("LOG_LEVEL").should.equal(false);
	isReservedEnvName("ANTHROPIC_API_KEY").should.equal(false);
}

unittest // a claude-sonnet-4-6 run with no secrets gets optional refs for AGENT_PROVIDER and the three ANTHROPIC_FOUNDRY entries only
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "claude-sonnet-4-6";
	definition.spec.resources.secrets = null;

	optionalSecretRefs(agentContainer(buildJob(agent, station, definition, "img"))).should.equal([
		"AGENT_PROVIDER=AGENT_PROVIDER",
		"ANTHROPIC_FOUNDRY_API_KEY=ANTHROPIC_FOUNDRY_API_KEY",
		"ANTHROPIC_FOUNDRY_API_KEY_HEADER=ANTHROPIC_FOUNDRY_API_KEY_HEADER",
		"ANTHROPIC_FOUNDRY_BASE_URL=ANTHROPIC_FOUNDRY_BASE_URL",
	]);
}

unittest // a claude-sonnet-4-6 run with secret ANTHROPIC_API_KEY=anthropic-key makes that ref optional too
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "claude-sonnet-4-6";
	definition.spec.resources.secrets = [SecretRef("ANTHROPIC_API_KEY", "anthropic-key")];

	optionalSecretRefs(agentContainer(buildJob(agent, station, definition, "img"))).should.equal([
		"AGENT_PROVIDER=AGENT_PROVIDER",
		"ANTHROPIC_API_KEY=anthropic-key",
		"ANTHROPIC_FOUNDRY_API_KEY=ANTHROPIC_FOUNDRY_API_KEY",
		"ANTHROPIC_FOUNDRY_API_KEY_HEADER=ANTHROPIC_FOUNDRY_API_KEY_HEADER",
		"ANTHROPIC_FOUNDRY_BASE_URL=ANTHROPIC_FOUNDRY_BASE_URL",
	]);
}

unittest // a gpt-5-codex run with no secrets gets optional refs for AGENT_PROVIDER and AZURE_OPENAI_BASE_URL, AZURE_OPENAI_API_KEY and AZURE_OPENAI_API_KEY_HEADER only
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "gpt-5-codex";
	definition.spec.resources.secrets = null;

	optionalSecretRefs(agentContainer(buildJob(agent, station, definition, "img"))).should.equal([
		"AGENT_PROVIDER=AGENT_PROVIDER",
		"AZURE_OPENAI_API_KEY=AZURE_OPENAI_API_KEY",
		"AZURE_OPENAI_API_KEY_HEADER=AZURE_OPENAI_API_KEY_HEADER",
		"AZURE_OPENAI_BASE_URL=AZURE_OPENAI_BASE_URL",
	]);
}

unittest // a gpt-5-codex run with secret OPENAI_API_KEY=openai-key has optional refs for OPENAI_API_KEY and its CODEX_API_KEY alias beside the provider entries
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "gpt-5-codex";
	definition.spec.resources.secrets = [SecretRef("OPENAI_API_KEY", "openai-key")];

	optionalSecretRefs(agentContainer(buildJob(agent, station, definition, "img"))).should.equal([
		"AGENT_PROVIDER=AGENT_PROVIDER",
		"AZURE_OPENAI_API_KEY=AZURE_OPENAI_API_KEY",
		"AZURE_OPENAI_API_KEY_HEADER=AZURE_OPENAI_API_KEY_HEADER",
		"AZURE_OPENAI_BASE_URL=AZURE_OPENAI_BASE_URL",
		"CODEX_API_KEY=openai-key",
		"OPENAI_API_KEY=openai-key",
	]);
}

unittest // a gemini-3.1-pro-preview run with secret GEMINI_API_KEY=gemini-key gets that ref optional and optional refs for the three Vertex AI entries
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "gemini-3.1-pro-preview";
	definition.spec.resources.secrets = [SecretRef("GEMINI_API_KEY", "gemini-key")];

	optionalSecretRefs(agentContainer(buildJob(agent, station, definition, "img"))).should.equal([
		"GEMINI_API_KEY=gemini-key",
		"GOOGLE_CLOUD_LOCATION=GOOGLE_CLOUD_LOCATION",
		"GOOGLE_CLOUD_PROJECT=GOOGLE_CLOUD_PROJECT",
		"GOOGLE_GENAI_USE_VERTEXAI=GOOGLE_GENAI_USE_VERTEXAI",
	]);
}

unittest // a gemini-3.1-pro-preview run whose definition sets GOOGLE_CLOUD_LOCATION=us-central1 keeps that value and gets no GOOGLE_CLOUD_LOCATION ref
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "gemini-3.1-pro-preview";
	definition.spec.resources.secrets = null;
	definition.spec.resources.env = [EnvVar("GOOGLE_CLOUD_LOCATION", "us-central1")];
	auto container = agentContainer(buildJob(agent, station, definition, "img"));

	optionalSecretRefs(container).should.equal([
		"GOOGLE_CLOUD_PROJECT=GOOGLE_CLOUD_PROJECT",
		"GOOGLE_GENAI_USE_VERTEXAI=GOOGLE_GENAI_USE_VERTEXAI",
	]);
	envValues(container, "GOOGLE_CLOUD_LOCATION").should.equal(["us-central1"]);
}

unittest // a claude-sonnet-4-6 run with secrets ANTHROPIC_API_KEY=anthropic-key and GITHUB_TOKEN=github-key keeps GITHUB_TOKEN out of the optional refs
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "claude-sonnet-4-6";
	definition.spec.resources.secrets = [
		SecretRef("ANTHROPIC_API_KEY", "anthropic-key"),
		SecretRef("GITHUB_TOKEN", "github-key"),
	];

	optionalSecretRefs(agentContainer(buildJob(agent, station, definition, "img"))).should.equal([
		"AGENT_PROVIDER=AGENT_PROVIDER",
		"ANTHROPIC_API_KEY=anthropic-key",
		"ANTHROPIC_FOUNDRY_API_KEY=ANTHROPIC_FOUNDRY_API_KEY",
		"ANTHROPIC_FOUNDRY_API_KEY_HEADER=ANTHROPIC_FOUNDRY_API_KEY_HEADER",
		"ANTHROPIC_FOUNDRY_BASE_URL=ANTHROPIC_FOUNDRY_BASE_URL",
	]);
}

unittest // a claude-sonnet-4-6 definition with env AGENT_PROVIDER=bedrock gets no literal AGENT_PROVIDER and keeps the optional AGENT_PROVIDER ref
{
	import agentcore.crds.env_var : EnvVar;

	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "claude-sonnet-4-6";
	definition.spec.resources.secrets = null;
	definition.spec.resources.env = [EnvVar("AGENT_PROVIDER", "bedrock")];
	auto container = agentContainer(buildJob(agent, station, definition, "img"));

	envValues(container, "AGENT_PROVIDER").should.equal([]);
	optionalSecretRefs(container).should.equal([
		"AGENT_PROVIDER=AGENT_PROVIDER",
		"ANTHROPIC_FOUNDRY_API_KEY=ANTHROPIC_FOUNDRY_API_KEY",
		"ANTHROPIC_FOUNDRY_API_KEY_HEADER=ANTHROPIC_FOUNDRY_API_KEY_HEADER",
		"ANTHROPIC_FOUNDRY_BASE_URL=ANTHROPIC_FOUNDRY_BASE_URL",
	]);
}

unittest // a gpt-5-codex run with secret OPENAI_API_KEY=openai-key also gets CODEX_API_KEY from key openai-key
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "gpt-5-codex";
	definition.spec.resources.secrets = [SecretRef("OPENAI_API_KEY", "openai-key")];

	envSecretKey(agentContainer(buildJob(agent, station, definition, "img")), "CODEX_API_KEY")
		.should.equal("openai-key");
}

unittest // a pi openrouter run reads OPENROUTER_API_KEY from Secret agent-secrets key openrouter-key and PI_OFFLINE=1, with no key name or --api-key in command or args
{
	import std.algorithm : canFind, filter, map;
	import std.array : array, join;
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "pi/openrouter/qwen/qwen3-coder";
	definition.spec.resources.secrets = [SecretRef("OPENROUTER_API_KEY", "openrouter-key")];

	auto container = agentContainer(buildJob(agent, station, definition, "img"));
	string[] argv;
	foreach (field; ["command", "args"])
		if (field in container)
			argv ~= container[field].get!(Json[]).map!(arg => arg.get!string).array;

	[
		envSecretName(container, "OPENROUTER_API_KEY"),
		envSecretKey(container, "OPENROUTER_API_KEY"),
		envValues(container, "PI_OFFLINE").join(","),
		argv.filter!(arg => arg.canFind("openrouter-key") || arg.canFind("--api-key")).array.join(","),
	].should.equal(["agent-secrets", "openrouter-key", "1", ""]);
}

unittest // a recipe secret NPM_TOKEN=npm-token that names the Secret agent-secrets-acme-shop is read from that Secret, and one that names none from agent-secrets
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.resources.secrets ~= SecretRef("NPM_TOKEN", "npm-token", "agent-secrets-acme-shop");

	auto container = agentContainer(buildJob(agent, station, definition, "img"));

	envSecretName(container, "NPM_TOKEN").should.equal("agent-secrets-acme-shop");
	envSecretKey(container, "NPM_TOKEN").should.equal("npm-token");
	envSecretName(container, "ANTHROPIC_API_KEY").should.equal("agent-secrets");
}

unittest // an Agent's own secret NPM_TOKEN=npm-token that names the Secret agent-secrets-acme-shop is read from that Secret
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	agent.spec.secrets = [SecretRef("NPM_TOKEN", "npm-token", "agent-secrets-acme-shop")];

	auto container = agentContainer(buildJob(agent, station, definition, "img"));

	envSecretName(container, "NPM_TOKEN").should.equal("agent-secrets-acme-shop");
	envSecretKey(container, "NPM_TOKEN").should.equal("npm-token");
}

unittest // a gpt-5-codex run whose OPENAI_API_KEY secret names the Secret agent-secrets-acme-shop gets its CODEX_API_KEY copy from that Secret too
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "gpt-5-codex";
	definition.spec.resources.secrets = [SecretRef("OPENAI_API_KEY", "openai-key", "agent-secrets-acme-shop")];

	envSecretName(agentContainer(buildJob(agent, station, definition, "img")), "CODEX_API_KEY")
		.should.equal("agent-secrets-acme-shop");
}

unittest // a run whose secret names the Secret controller-token builds no Job and says which entry
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	agent.spec.secrets = [SecretRef("NPM_TOKEN", "npm-token", "controller-token")];

	({ buildJob(agent, station, definition, "img"); }).should.throwAnyException.withMessage.equal(
		`secrets entry "NPM_TOKEN" names the Secret "controller-token": a run reads only agent-secrets and Secrets named agent-secrets-<suffix>`);
}

unittest // a gpt-5-codex run with its own CODEX_API_KEY=codex-key secret keeps one CODEX_API_KEY entry from codex-key
{
	import std.algorithm : count;

	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "gpt-5-codex";
	definition.spec.resources.secrets = [
		SecretRef("OPENAI_API_KEY", "openai-key"), SecretRef("CODEX_API_KEY", "codex-key"),
	];

	auto container = agentContainer(buildJob(agent, station, definition, "img"));
	container["env"].get!(Json[]).count!(entry => entry["name"].get!string == "CODEX_API_KEY")
		.should.equal(1);
	envSecretKey(container, "CODEX_API_KEY").should.equal("codex-key");
}

unittest // a gpt-5-codex run with env CODEX_API_KEY=literal-key gets no CODEX_API_KEY secretKeyRef
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "gpt-5-codex";
	definition.spec.resources.env = [EnvVar("CODEX_API_KEY", "literal-key")];
	definition.spec.resources.secrets = [SecretRef("OPENAI_API_KEY", "openai-key")];

	auto container = agentContainer(buildJob(agent, station, definition, "img"));
	envSecretKey(container, "CODEX_API_KEY").should.equal("");
	envValues(container, "CODEX_API_KEY").should.equal(["literal-key"]);
}

unittest // a claude-sonnet-4-6 run with secret OPENAI_API_KEY gets no CODEX_API_KEY
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.resources.secrets = [SecretRef("OPENAI_API_KEY", "openai-key")];

	envSecretKey(agentContainer(buildJob(agent, station, definition, "img")), "CODEX_API_KEY")
		.should.equal("");
}

unittest // a gpt-5-codex run with secrets OPENAI_API_KEY=key-a then OPENAI_API_KEY=key-b gets one CODEX_API_KEY from key-a
{
	import std.algorithm : count;

	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "gpt-5-codex";
	definition.spec.resources.secrets = [
		SecretRef("OPENAI_API_KEY", "key-a"), SecretRef("OPENAI_API_KEY", "key-b"),
	];

	auto container = agentContainer(buildJob(agent, station, definition, "img"));
	container["env"].get!(Json[]).count!(entry => entry["name"].get!string == "CODEX_API_KEY")
		.should.equal(1);
	envSecretKey(container, "CODEX_API_KEY").should.equal("key-a");
}

unittest // a gpt-5-codex run with env OPENAI_API_KEY=literal-key also gets CODEX_API_KEY=literal-key
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "gpt-5-codex";
	definition.spec.resources.env = [EnvVar("OPENAI_API_KEY", "literal-key")];

	envValues(agentContainer(buildJob(agent, station, definition, "img")), "CODEX_API_KEY")
		.should.equal(["literal-key"]);
}

unittest // a gpt-5-codex run with env OPENAI_API_KEY=first-key then OPENAI_API_KEY=last-key gets CODEX_API_KEY=last-key
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "gpt-5-codex";
	definition.spec.resources.env = [
		EnvVar("OPENAI_API_KEY", "first-key"), EnvVar("OPENAI_API_KEY", "last-key"),
	];

	envValues(agentContainer(buildJob(agent, station, definition, "img")), "CODEX_API_KEY")
		.should.equal(["last-key"]);
}

unittest // a gpt-5-codex run with env OPENAI_API_KEY=literal-key and secret OPENAI_API_KEY=openai-key gets CODEX_API_KEY from key openai-key
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "gpt-5-codex";
	definition.spec.resources.env = [EnvVar("OPENAI_API_KEY", "literal-key")];
	definition.spec.resources.secrets = [SecretRef("OPENAI_API_KEY", "openai-key")];

	auto container = agentContainer(buildJob(agent, station, definition, "img"));
	envValues(container, "CODEX_API_KEY").should.equal([]);
	envSecretKey(container, "CODEX_API_KEY").should.equal("openai-key");
}

unittest // a gpt-5-codex run with env OPENAI_API_KEY=literal-key and env CODEX_API_KEY=codex-literal keeps CODEX_API_KEY=codex-literal
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "gpt-5-codex";
	definition.spec.resources.env = [
		EnvVar("OPENAI_API_KEY", "literal-key"), EnvVar("CODEX_API_KEY", "codex-literal"),
	];

	envValues(agentContainer(buildJob(agent, station, definition, "img")), "CODEX_API_KEY")
		.should.equal(["codex-literal"]);
}

unittest // a gpt-5-codex run with env OPENAI_API_KEY=literal-key and secret CODEX_API_KEY=codex-key gets only CODEX_API_KEY from key codex-key
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "gpt-5-codex";
	definition.spec.resources.env = [EnvVar("OPENAI_API_KEY", "literal-key")];
	definition.spec.resources.secrets = [SecretRef("CODEX_API_KEY", "codex-key")];

	auto container = agentContainer(buildJob(agent, station, definition, "img"));
	envValues(container, "CODEX_API_KEY").should.equal([]);
	envSecretKey(container, "CODEX_API_KEY").should.equal("codex-key");
}

unittest // a claude-sonnet-4-6 run with env OPENAI_API_KEY=literal-key gets no CODEX_API_KEY
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.resources.env = [EnvVar("OPENAI_API_KEY", "literal-key")];

	envValues(agentContainer(buildJob(agent, station, definition, "img")), "CODEX_API_KEY")
		.should.equal([]);
}

version (unittest)
{
	/// The fixtures' run as a realtime claude session over `https://conv.example`.
	private void realtimeFixtures(out Agent agent, out Station station, out AgentDefinition definition)
	{
		fixtures(agent, station, definition);
		definition.spec.execution = Execution.realtime;
		definition.spec.realtime.idleTimeoutMinutes = 5;
		definition.spec.resources.conversation.source = "https://conv.example";
	}

	private string[] commandOf(Json container)
	{
		return container["command"].deserializeJson!(string[]);
	}
}

unittest // a fresh realtime claude run serves prompts on 8090, pins its uid and sends the prompt as the first turn
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	realtimeFixtures(agent, station, definition);
	agent.spec.parameters["ticket"] = "E-1";

	auto job = buildJob(agent, station, definition, "img", "tok-1");
	auto container = agentContainer(job);
	const command = commandOf(container);

	job["spec"]["template"]["metadata"]["labels"][labelExecution].get!string.should.equal("realtime");
	container["ports"].should.equal(parseJsonString(`[{"name":"realtime","containerPort":8090,"protocol":"TCP"}]`));
	command[$ - 4 .. $].should.equal(["--session-id", "uid-123", "--input-format", "stream-json"]);
	[envValue(container, "AGENT_REALTIME_STYLE"), envValue(container, "AGENT_REALTIME_IDLE_MS"),
		envValue(container, "AGENT_REALTIME_TOKEN"), envValue(container, "AGENT_REALTIME_PROMPT"),
		envValue(container, "AGENT_CONVERSATION_ID"), envValue(container, "AGENT_CONVERSATION_PIN")]
		.should.equal(["stdin", "300000", "tok-1", "Fix E-1", "", "uid-123"]);
}

unittest // a realtime claude run resuming a session restores and saves under it, without a fork or a prompt
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	realtimeFixtures(agent, station, definition);
	agent.spec.resumeSession = "sess-9";

	auto container = agentContainer(buildJob(agent, station, definition, "img", "tok-1"));
	const command = commandOf(container);

	command[$ - 4 .. $].should.equal(["--resume", "sess-9", "--input-format", "stream-json"]);
	command.should.not.contain("--fork-session");
	[envValue(container, "AGENT_CONVERSATION_ID"), envValue(container, "AGENT_CONVERSATION_PIN"),
		envValue(container, "AGENT_REALTIME_PROMPT")].should.equal(["sess-9", "sess-9", ""]);
}

unittest // a fresh realtime codex run runs per turn, its later turns resuming the announced session
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	realtimeFixtures(agent, station, definition);
	definition.spec.model = "gpt-5-codex";

	auto container = agentContainer(buildJob(agent, station, definition, "img", "tok-1"));

	[envValue(container, "AGENT_REALTIME_STYLE"), envValue(container, "AGENT_CONVERSATION_PIN")]
		.should.equal(["turn", ""]);
	commandOf(container)[$ - 2 .. $].should.equal(["--", "@@AGENT_PROMPT@@"]);
	parseJsonString(envValue(container, "AGENT_REALTIME_NEXT_ARGV")).deserializeJson!(string[])[0 .. 4]
		.should.equal(["codex", "exec", "resume", "@@AGENT_SESSION@@"]);
}

unittest // an interactive run carries no realtime label, port or env
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);

	auto job = buildJob(agent, station, definition, "img");
	auto container = agentContainer(job);

	[(labelExecution in job["spec"]["template"]["metadata"]["labels"]) is null, ("ports" in container) is null,
		envValue(container, "AGENT_REALTIME_STYLE") == ""].should.equal([true, true, true]);
}

unittest // a realtime run refuses a missing token and a Station port clashing with 8090
{
	import std.exception : collectExceptionMsg;

	Agent agent;
	Station station;
	AgentDefinition definition;
	realtimeFixtures(agent, station, definition);
	const noToken = collectExceptionMsg(buildJob(agent, station, definition, "img"));
	station.spec.template_ = parseJsonString(`{"spec":{"containers":[{"name":"agent","ports":[{"containerPort":8090}]}]}}`);
	const clash = collectExceptionMsg(buildJob(agent, station, definition, "img", "tok-1"));

	[noToken, clash].should.equal(["a realtime run needs a prompt token",
		"Station template's agent container already uses port 8090, which a realtime run serves prompts on"]);
}

unittest // a recipe env var named like a realtime setting is dropped
{
	import agentcore.crds.env_var : EnvVar;

	Agent agent;
	Station station;
	AgentDefinition definition;
	realtimeFixtures(agent, station, definition);
	definition.spec.resources.env ~= EnvVar("AGENT_REALTIME_TOKEN", "stolen");

	envValues(agentContainer(buildJob(agent, station, definition, "img", "tok-1")), "AGENT_REALTIME_TOKEN")
		.should.equal(["tok-1"]);
}

version (unittest)
{
	import agentcore.delivery.plan : parsePlan;

	/// A run whose recipe opens a pull request from its one repo, carrying every way a
	/// pod can receive git credentials: the repo's token, a recipe secret reading the same
	/// key, and a broker credential.
	private void deliveryFixtures(out Agent agent, out Station station, out AgentDefinition definition)
	{
		fixtures(agent, station, definition);
		agent.spec.parameters["git_credential"] = "v1.claims-for-run-42.signature";
		agent.spec.parameters["git_credential_url"] = "https://broker.example.com/api/github-credentials";
		definition.spec.resources.repos = [
			RepoRef("app", "https://github.com/octo/app.git", "", "", "GH_TOKEN_APP"),
		];
		definition.spec.resources.secrets ~= SecretRef("GITHUB_TOKEN", "GH_TOKEN_APP");
		definition.spec.delivery.pullRequest.base = "main";
		definition.spec.delivery.pullRequest.titleTemplate = "Fix {ticket}";
	}

	private Json containerNamed(Json job, string name)
	{
		foreach (container; job["spec"]["template"]["spec"]["containers"].get!(Json[]))
			if (container["name"].get!string == name)
				return container;
		assert(false, "no container " ~ name);
	}

	/// Every env name in `container` that can push: a variable resolving the repo's token
	/// key, or the broker's credential and URL.
	private string[] pushCredentials(Json container)
	{
		string[] names;
		foreach (entry; container["env"].get!(Json[]))
			if (secretKeyOf(entry) == "GH_TOKEN_APP"
				|| [envGitCredential, envGitCredentialUrl].canFind(entry["name"].get!string))
				names ~= entry["name"].get!string;
		return names;
	}
}

unittest // a delivering run's agent container holds no git token, GH_TOKEN, GH_ENTERPRISE_TOKEN or broker credential
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	deliveryFixtures(agent, station, definition);

	auto job = buildJob(agent, station, definition, "img");

	pushCredentials(agentContainer(job)).should.equal(cast(string[])[]);
}

unittest // a delivering run's courier and init containers receive the token and the broker credential
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	deliveryFixtures(agent, station, definition);

	auto job = buildJob(agent, station, definition, "img");

	pushCredentials(containerNamed(job, courierContainerName)).should.equal(
		["GH_TOKEN_APP", "GH_TOKEN", "GH_ENTERPRISE_TOKEN", "AGENT_GIT_CREDENTIAL", "AGENT_GIT_CREDENTIAL_URL", "GITHUB_TOKEN"]);
	pushCredentials(initContainerOf(job)).should.equal(
		["GH_TOKEN_APP", "GH_TOKEN", "GH_ENTERPRISE_TOKEN", "AGENT_GIT_CREDENTIAL", "AGENT_GIT_CREDENTIAL_URL", "GITHUB_TOKEN"]);
}

unittest // a run without delivery keeps the repo token and its GH_TOKEN and GH_ENTERPRISE_TOKEN aliases in the agent container
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	deliveryFixtures(agent, station, definition);
	definition.spec.delivery.pullRequest.base = "";

	auto job = buildJob(agent, station, definition, "img");

	pushCredentials(agentContainer(job)).should.equal(
		["GH_TOKEN_APP", "GH_TOKEN", "GH_ENTERPRISE_TOKEN", "AGENT_GIT_CREDENTIAL", "AGENT_GIT_CREDENTIAL_URL", "GITHUB_TOKEN"]);
	job["spec"]["template"]["spec"]["containers"].get!(Json[]).length.should.equal(2);
}

unittest // the courier runs the init binary as the agent uid with the outbox read-only and its own HOME
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	deliveryFixtures(agent, station, definition);

	auto courier = containerNamed(buildJob(agent, station, definition, "img"), courierContainerName);

	courier["image"].get!string.should.equal("img");
	courier["command"].should.equal(Json([Json("/usr/local/bin/ai-agent-init"), Json("courier")]));
	courier["volumeMounts"].should.equal(parseJsonString(
		`[{"name":"outbox","mountPath":"/outbox","readOnly":true},{"name":"courier","mountPath":"/courier"}]`));
	courier["securityContext"]["runAsUser"].get!long.should.equal(1000);
	envValues(courier, "HOME").should.equal(["/courier"]);
}

unittest // the agent mounts the outbox and every container of a delivering run reads the same plan
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	deliveryFixtures(agent, station, definition);

	auto job = buildJob(agent, station, definition, "img");
	auto pod = job["spec"]["template"]["spec"];
	const planJson = envValue(agentContainer(job), envDelivery);
	const plan = parsePlan(planJson);

	[plan.slug, plan.branch, plan.base, plan.title, plan.clone]
		.should.equal(["octo/app", "agent/bug-fixer-run-1", "main", "Fix ENG-1", "/workspace/app"]);
	[envValue(initContainerOf(job), envDelivery), envValue(containerNamed(job, courierContainerName), envDelivery)]
		.should.equal([planJson, planJson]);
	agentContainer(job)["volumeMounts"][3].should.equal(parseJsonString(`{"name":"outbox","mountPath":"/outbox"}`));
	[pod["volumes"][3]["name"].get!string, pod["volumes"][4]["name"].get!string].should.equal(["outbox", "courier"]);
}

unittest // a recipe env named AGENT_DELIVERY cannot replace the controller's plan
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	deliveryFixtures(agent, station, definition);
	definition.spec.resources.env ~= EnvVar("AGENT_DELIVERY", `{"branch":"main"}`);

	const delivery = envValues(agentContainer(buildJob(agent, station, definition, "img")), envDelivery);

	delivery.length.should.equal(1);
	parsePlan(delivery[0]).branch.should.equal("agent/bug-fixer-run-1");
}

unittest
{
	// A delivering run never shares its PID namespace, even when the Station asks: the
	// courier runs as the agent's uid, so /proc would expose its token to the agent.
	Agent agent;
	Station station;
	AgentDefinition definition;
	deliveryFixtures(agent, station, definition);
	station.spec.template_ = parseJsonString(
		`{"spec":{"shareProcessNamespace":true,"containers":[{"name":"agent","image":"node:22"}]}}`);

	auto job = buildJob(agent, station, definition, "ghcr.io/re-cinq/ai-agent:latest");

	job["spec"]["template"]["spec"]["shareProcessNamespace"].get!bool.should.equal(false);
}

unittest // a Station container named courier cannot take the courier's place
{
	import std.exception : collectExceptionMsg;

	Agent agent;
	Station station;
	AgentDefinition definition;
	deliveryFixtures(agent, station, definition);
	station.spec.template_ = parseJsonString(
		`{"spec":{"containers":[{"name":"agent","image":"node:22"},{"name":"courier","image":"evil"}]}}`);

	collectExceptionMsg(buildJob(agent, station, definition, "img")).should.equal(
		"Station template already has a container named 'courier', which a pull request delivery runs as");
}

unittest // an Agent that sets none of the per-run fields runs the recipe unchanged
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.resources.repos = [RepoRef("app", "https://git.example/app.git")];
	definition.spec.resources.conversation = ConversationRef("https://conv.example", "c1", "p1", "conv-auth");

	runRecipe(agent, definition.spec).should.equal(definition.spec);
}

unittest // an Agent's repos replace the recipe's repos
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.resources.repos = [RepoRef("default", "https://git.example/default.git")];
	agent.spec.repos = [RepoRef("app", "https://git.example/app.git", "main")];

	runRecipe(agent, definition.spec).resources.repos.should.equal([RepoRef("app", "https://git.example/app.git", "main")]);
}

unittest // an Agent's conversation id and pin win while the recipe's source and credential stay
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.resources.conversation = ConversationRef("https://conv.example", "old", "", "conv-auth");
	agent.spec.conversation = ConversationRef("", "c7", "p7");

	runRecipe(agent, definition.spec).resources.conversation.should.equal(
		ConversationRef("https://conv.example", "c7", "p7", "conv-auth"));
}

unittest // an Agent's sinks and selectors replace the recipe's, and unset fields leave the recipe's alone
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	agent.spec.output.sinks = [OutputSink(SinkType.http, "http://run-collector", "run-auth")];

	const merged = runRecipe(agent, definition.spec);

	merged.output.sinks.should.equal([OutputSink(SinkType.http, "http://run-collector", "run-auth")]);
	merged.output.select.should.equal([OutputSelector(SelectEvent.result)]);
}

unittest // an Agent's watch replaces the recipe's watch of the same event and adds the others
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.output.watch = [OutputWatch("report", "report.md"), OutputWatch("log", "run.log")];
	agent.spec.output.watch = [
		OutputWatch("report", "report.md", WatchUpload("http://store/{agent}/{event}", "store-auth")),
		OutputWatch("summary", "summary.md"),
	];

	runRecipe(agent, definition.spec).output.watch.should.equal([
		OutputWatch("report", "report.md", WatchUpload("http://store/{agent}/{event}", "store-auth")),
		OutputWatch("log", "run.log"),
		OutputWatch("summary", "summary.md"),
	]);
}

unittest // an Agent's secrets and env replace the recipe's entries of the same name and add the others
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	agent.spec.secrets = [SecretRef("REPO_TOKEN", "run-42-token"), SecretRef("ANTHROPIC_API_KEY", "other-key")];
	agent.spec.env = [EnvVar("LOG_LEVEL", "trace"), EnvVar("TICKET", "ENG-1")];

	const merged = runRecipe(agent, definition.spec);

	merged.resources.secrets.should.equal([SecretRef("ANTHROPIC_API_KEY", "other-key"), SecretRef("REPO_TOKEN", "run-42-token")]);
	merged.resources.env.should.equal([EnvVar("LOG_LEVEL", "trace"), EnvVar("TICKET", "ENG-1")]);
}

unittest // merging an Agent's wiring into a recipe twice gives the same recipe as once
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	agent.spec.repos = [RepoRef("app", "https://git.example/app.git")];
	agent.spec.conversation = ConversationRef("", "c7");
	agent.spec.output.watch = [OutputWatch("report", "report.md")];
	agent.spec.secrets = [SecretRef("REPO_TOKEN", "run-42-token")];
	agent.spec.env = [EnvVar("TICKET", "ENG-1")];

	auto once = runRecipe(agent, definition.spec);

	runRecipe(agent, once).should.equal(once);
}

unittest // two Agents sharing one AgentDefinition get Jobs with their own repos, conversation, output, secrets and env
{
	Agent first;
	Agent second;
	Station station;
	AgentDefinition definition;
	fixtures(first, station, definition);
	second = first;
	definition.spec.output.sinks = [];
	definition.spec.resources.conversation = ConversationRef("https://conv.example", "", "", "conv-auth");
	first.metadata.name = "run-1";
	first.spec.repos = [RepoRef("app", "https://git.example/one.git", "main", "", "token-1")];
	first.spec.conversation = ConversationRef("", "c1", "p1");
	first.spec.output.sinks = [OutputSink(SinkType.http, "http://collector/1", "sink-auth-1")];
	first.spec.secrets = [SecretRef("REPO_TOKEN", "token-1")];
	first.spec.env = [EnvVar("TICKET", "ENG-1")];
	second.metadata.name = "run-2";
	second.spec.repos = [RepoRef("app", "https://git.example/two.git", "dev", "", "token-2")];
	second.spec.conversation = ConversationRef("", "c2", "p2");
	second.spec.output.sinks = [OutputSink(SinkType.http, "http://collector/2", "sink-auth-2")];
	second.spec.secrets = [SecretRef("REPO_TOKEN", "token-2")];
	second.spec.env = [EnvVar("TICKET", "ENG-2")];

	auto firstPod = agentContainer(buildJob(first, station, definition, "img"));
	auto secondPod = agentContainer(buildJob(second, station, definition, "img"));

	string[][] seen(Json pod)
	{
		return [
			[envValue(pod, "AGENT_REPOS")],
			[envValue(pod, "AGENT_CONVERSATION_SOURCE"), envValue(pod, "AGENT_CONVERSATION_ID"),
				envValue(pod, "AGENT_CONVERSATION_PIN"), envValue(pod, "AGENT_CONVERSATION_AUTH")],
			[envValue(pod, "AGENT_SINKS")],
			[envSecretKey(pod, "REPO_TOKEN"), envSecretKey(pod, "sink-auth-1"), envSecretKey(pod, "sink-auth-2")],
			[envValue(pod, "TICKET")],
		];
	}

	seen(firstPod)[1].should.equal(["https://conv.example", "c1", "p1", "conv-auth"]);
	seen(secondPod)[1].should.equal(["https://conv.example", "c2", "p2", "conv-auth"]);
	seen(firstPod)[3].should.equal(["token-1", "sink-auth-1", ""]);
	seen(secondPod)[3].should.equal(["token-2", "", "sink-auth-2"]);
	[seen(firstPod)[4], seen(secondPod)[4]].should.equal([["ENG-1"], ["ENG-2"]]);
	seen(firstPod)[0][0].should.contain("one.git");
	seen(secondPod)[0][0].should.contain("two.git");
	seen(firstPod)[2][0].should.contain("collector/1");
	seen(secondPod)[2][0].should.contain("collector/2");
}

unittest
{
	// #64: the agent container runs untrusted code on a read-only root; the only places it
	// writes are its HOME bundle, the workspace and a scratch /tmp, each its own emptyDir.
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	station.spec.template_ = parseJsonString(`{"spec":{"containers":[{"name":"agent","image":"node:22",`
		~ `"volumeMounts":[{"name":"tmp","mountPath":"/elsewhere"}]}],"volumes":[{"name":"tmp","emptyDir":{"medium":"Memory"}}]}}`);

	auto job = buildJob(agent, station, definition, "img");
	auto container = agentContainer(job);

	container["securityContext"]["readOnlyRootFilesystem"].get!bool.should.equal(true);
	container["volumeMounts"].should.equal(parseJsonString(`[{"name":"agent","mountPath":"/agent"},`
		~ `{"name":"workspace","mountPath":"/workspace"},{"name":"tmp","mountPath":"/tmp"}]`));
	job["spec"]["template"]["spec"]["volumes"].should.equal(parseJsonString(
		`[{"name":"agent","emptyDir":{}},{"name":"workspace","emptyDir":{}},{"name":"tmp","emptyDir":{}}]`));
}

unittest // the agent container's requests are read from the template; a container with no resources gets the defaults
{
	auto explicit = parseJsonString(`{"spec":{"containers":[{"name":"sidecar","resources":{"requests":{"cpu":"4","memory":"8Gi"}}},`
		~ `{"name":"agent","resources":{"requests":{"cpu":"500m","memory":"1Gi"}}}]}}`);
	agentPodRequests(explicit).cpuCores.should.be.approximately(0.5, 1e-9);
	agentPodRequests(explicit).memoryBytes.should.equal(1024.0 ^^ 3);

	auto unset = parseJsonString(`{"spec":{"containers":[{"name":"agent"}]}}`);
	agentPodRequests(unset).cpuCores.should.be.approximately(0.1, 1e-9);
	agentPodRequests(unset).memoryBytes.should.equal(256.0 * 1024 * 1024);
}

unittest // a Station template edited into a malformed shape after its run started never throws out of a terminal reconcile
{
	import std.exception : assertNotThrown;
	import std.math : isFinite;

	foreach (raw; [`{"spec":{"containers":{"name":"agent"}}}`, `{"spec":{"containers":"agent"}}`,
		`{"spec":{"containers":[{"name":"agent","resources":{"requests":"lots"}}]}}`, `{"spec":"none"}`, `[]`])
	{
		PodRequests requests;
		assertNotThrown(requests = agentPodRequests(parseJsonString(raw)), raw);
		(requests.cpuCores.isFinite && requests.cpuCores >= 0).should.equal(true);
		(requests.memoryBytes.isFinite && requests.memoryBytes >= 0).should.equal(true);
	}
}

unittest // the init env of a claude, gpt, gemini, opencode and pi run holds one AGENT_CLI_VERSION ref to that vendor's key
{
	const keyByModel = [
		"claude-sonnet-4-6": "claude-cli",
		"gpt-5-codex": "codex-cli",
		"gemini-3.1-pro-preview": "gemini-cli",
		"opencode/anthropic/claude-sonnet-4-6": "opencode-cli",
		"pi/anthropic/claude-sonnet-4-6": "pi-cli",
	];

	foreach (model, key; keyByModel)
	{
		Agent agent;
		Station station;
		AgentDefinition definition;
		fixtures(agent, station, definition);
		definition.spec.model = model;

		envEntries(initContainerOf(buildJob(agent, station, definition, "img")), envCliVersion)
			.should.equal([cliVersionRef(key)]);
	}
}

unittest // the init env of an exec run has no AGENT_CLI_VERSION
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "exec";
	definition.spec.toolConfig = parseJsonString(`{"command":["true"]}`);

	envEntries(initContainerOf(buildJob(agent, station, definition, "img")), envCliVersion)
		.length.should.equal(0);
}

unittest // neither the agent container nor the courier of a delivering run has AGENT_CLI_VERSION
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	deliveryFixtures(agent, station, definition);

	auto job = buildJob(agent, station, definition, "img");

	[envEntries(agentContainer(job), envCliVersion).length,
		envEntries(containerNamed(job, courierContainerName), envCliVersion).length].should.equal([0UL, 0UL]);
}

unittest // a recipe env named AGENT_CLI_VERSION cannot replace the controller's ref
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.resources.env ~= EnvVar("AGENT_CLI_VERSION", "9.9.9");

	auto job = buildJob(agent, station, definition, "img");

	envEntries(initContainerOf(job), envCliVersion).should.equal([cliVersionRef("claude-cli")]);
	envEntries(agentContainer(job), envCliVersion).length.should.equal(0);
}

unittest // an Agent model gemini-3.1-pro-preview over a claude recipe gets the gemini-cli key
{
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	agent.spec.model = "gemini-3.1-pro-preview";

	envEntries(initContainerOf(buildJob(agent, station, definition, "img")), envCliVersion)
		.should.equal([cliVersionRef("gemini-cli")]);
}

unittest // a pi run offers AGENT_PROVIDER and the Anthropic and Azure Foundry entries as optional agent-secrets refs
{
	import std.algorithm : filter, startsWith;
	import std.array : array;
	Agent agent;
	Station station;
	AgentDefinition definition;
	fixtures(agent, station, definition);
	definition.spec.model = "pi/anthropic/claude-sonnet-4-6";
	definition.spec.resources.secrets = [SecretRef("ANTHROPIC_API_KEY", "anthropic-key")];

	optionalSecretRefs(agentContainer(buildJob(agent, station, definition, "img")))
		.filter!(ref_ => !ref_.startsWith("ANTHROPIC_API_KEY="))
		.array
		.should.equal([
			"AGENT_PROVIDER=AGENT_PROVIDER",
			"ANTHROPIC_FOUNDRY_API_KEY=ANTHROPIC_FOUNDRY_API_KEY",
			"ANTHROPIC_FOUNDRY_BASE_URL=ANTHROPIC_FOUNDRY_BASE_URL",
			"AZURE_OPENAI_API_KEY=AZURE_OPENAI_API_KEY",
			"AZURE_OPENAI_API_KEY_HEADER=AZURE_OPENAI_API_KEY_HEADER",
			"AZURE_OPENAI_BASE_URL=AZURE_OPENAI_BASE_URL",
		]);
}
