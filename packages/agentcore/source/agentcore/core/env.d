module agentcore.core.env;

import std.format : format;

// Environment variable names the controller injects into a run container and
// the supervisor reads. Shared here so the Job builder and the supervisor never
// drift apart.

enum envModel = "AGENT_MODEL";
enum envProvider = "AGENT_PROVIDER";
/// The values `AGENT_PROVIDER` may take.
immutable string[] supportedProviders = ["foundry"];
enum foundryProvider = supportedProviders[0];
/// The agent-secrets keys of the Anthropic Foundry endpoint, its API key, and the header
/// a gateway wants that key sent in (Claude and pi's `anthropic` provider).
enum anthropicFoundryBaseUrlKey = "ANTHROPIC_FOUNDRY_BASE_URL";
enum anthropicFoundryApiKeyKey = "ANTHROPIC_FOUNDRY_API_KEY";
enum anthropicFoundryApiKeyHeaderKey = "ANTHROPIC_FOUNDRY_API_KEY_HEADER";
/// The agent-secrets keys of the Azure OpenAI Foundry endpoint, its API key, and the header
/// a gateway that refuses `Authorization: Bearer` wants that key sent in (Codex and pi's `openai` provider).
enum azureOpenAiBaseUrlKey = "AZURE_OPENAI_BASE_URL";
enum azureOpenAiApiKeyKey = "AZURE_OPENAI_API_KEY";
enum azureOpenAiApiKeyHeaderKey = "AZURE_OPENAI_API_KEY_HEADER";

/// The refusal for an `AGENT_PROVIDER` outside `supportedProviders`. One text for the supervisor
/// and the Foundry provider steps; a step passes the shell expansion `$AGENT_PROVIDER` as `provider`.
string unsupportedProviderMessage(string provider) @safe pure
{
	return format!"unsupported %s '%s' (supported: %-(%s%|, %))"(envProvider, provider, supportedProviders);
}
enum envNotifyUrl = "AGENT_NOTIFY_URL";
enum envSinks = "AGENT_SINKS";
enum envParameters = "AGENT_PARAMETERS";
// A run credential and the broker that trades it for a git token scoped to the run's
// repo, minted at the moment git asks.
// Lifted out of the `git_credential` / `git_credential_url` parameters so the git
// credential helper reads two plain names instead of parsing AGENT_PARAMETERS.
enum envGitCredential = "AGENT_GIT_CREDENTIAL";
enum envGitCredentialUrl = "AGENT_GIT_CREDENTIAL_URL";
enum paramGitCredential = "git_credential";
enum paramGitCredentialUrl = "git_credential_url";

// HTTP sink delivery retry: a transient POST failure is retried with capped
// exponential backoff before the event is dropped (never fatal to the run).
enum envSinkRetryAttempts = "AGENT_SINK_RETRY_ATTEMPTS";
enum envSinkRetryBaseMs = "AGENT_SINK_RETRY_BASE_MS";
enum envSinkRetryMaxMs = "AGENT_SINK_RETRY_MAX_MS";
// The run's pull request delivery plan (agentcore.delivery.plan), set when the recipe has
// `delivery.pullRequest`. It holds names and paths, never a credential. Its presence
// tells the init to keep push auth out of the clone, the supervisor to bundle the work
// branch into the outbox, and the courier what to push and open.
enum envDelivery = "AGENT_DELIVERY";
enum envTargetRepo = "TARGET_REPO";
enum envBranch = "BRANCH_NAME";
enum envRepos = "AGENT_REPOS";
enum envWorkspace = "WORKSPACE_DIR";
enum envSelect = "AGENT_SELECT";
// JSON array of {event, path} the supervisor reads back once the agent exits, each
// raised as a named `kind:"file"` event carrying the file's contents (#188).
enum envWatch = "AGENT_WATCH";
// JSON array of {path, url, headers_secret} the init downloads into the workspace
// before the agent starts. Set on the init container only: the agent never needs the
// references, and a header secret they name stays out of the agent's environment.
enum envFiles = "AGENT_FILES";
/// Prefix of the shell-safe names the init exports each file's resolved header block
/// under (`AGENT_FILE_HEADERS_0`, ...), for the same reason as envConversationAuthValue:
/// the secret key a `headers_secret` names may not be a valid shell identifier.
enum envFileHeadersPrefix = "AGENT_FILE_HEADERS_";
// JSON array of the recipe's `mcp_servers`, for the init to write into the settings
// of a vendor whose CLI takes no MCP flag. Secret NAMES only: the credential a
// `headers_secret` names is injected on its own and expanded by the CLI at load.
enum envMcpServers = "AGENT_MCP_SERVERS";
// The recipe's `max_turns`, for the init to write into the settings of a vendor whose
// CLI has no turn-cap flag. Absent when the recipe sets none.
enum envMaxTurns = "AGENT_MAX_TURNS";
// Cap on the bytes the supervisor uploads for one `output.watch` entry with `upload`.
// Far above the inline cap, because the bytes never ride the event stream; still
// bounded, because the supervisor reads the file into memory to hash and send it.
enum envMaxUploadBytes = "MAX_UPLOAD_BYTES";
enum defaultMaxUploadBytes = 64 * 1024 * 1024;
/// Exit code of a run whose deadline expired, GNU `timeout`'s convention, distinct from any code the agent itself returns.
enum deadlineExitCode = 124;
// JSON array of skill names the init fetches into $HOME/.claude/skills for this run.
enum envSkills = "AGENT_SKILLS";
// Base URL of the skill/settings registry the init fetches skills + settings from.
enum envSkillsSource = "AGENT_SKILLS_SOURCE";
// The Authorization value the init sends with each skill download; init container only.
enum envSkillsAuthorization = "AGENT_SKILLS_AUTHORIZATION";
// The agent CLI version the init installs; init container only.
enum envCliVersion = "AGENT_CLI_VERSION";
// A previous run this one continues: the base URL its state archive is fetched from,
// and the opaque id identifying it. Empty id ⇒ fresh conversation.
enum envConversationSource = "AGENT_CONVERSATION_SOURCE";
enum envConversationId = "AGENT_CONVERSATION_ID";
// The id this run saves its own state as (a fork's destination).
enum envConversationPin = "AGENT_CONVERSATION_PIN";
// Name of the agent-secrets key holding the conversation registry's Authorization
// header. The controller injects that key as an env var of the same name; the pod
// resolves it back, so the credential never rides in argv or a command string.
enum envConversationAuth = "AGENT_CONVERSATION_AUTH";
/// The credential VALUE, exported by the init under a shell-safe name.
///
/// `AGENT_CONVERSATION_AUTH` holds the NAME of the injected secret key, and that
/// name comes from Kubernetes, where dashes are legal — `agent-events-auth`. A shell
/// will not propagate a variable whose name is not a valid shell identifier, so a
/// child process (`printenv`) can never see it, whatever the syntax. The init reads
/// it with getenv, where the name is just a string, and re-exports it as this.
enum envConversationAuthValue = "AGENT_CONVERSATION_CREDENTIAL";

// After the agent emits its terminal event, how long the supervisor waits for the
// process to exit on its own before escalating SIGTERM -> SIGKILL. Some agent CLIs
// finish their work but leave a lingering worker that keeps the process (and its
// stdout) open, so process exit alone is not a reliable "run is done" signal.
enum envExitGraceMs = "AGENT_EXIT_GRACE_MS";
enum defaultExitGraceMs = 5000;

// How long the supervisor waits at exit for the events still queued for its sinks. The
// terminal lifecycle event is the last of them, and a consumer that settles its work on
// that event never hears of a run whose supervisor left first. A minute covers a sink
// that is slow or mid-rollout; a dead one holds the pod no longer than this.
enum envSinkFlushMs = "AGENT_SINK_FLUSH_MS";
enum defaultSinkFlushMs = 60_000;

// The supervisor's own run deadline. An agent that neither exits nor emits a terminal
// event leaves the supervisor waiting until the kubelet kills the pod at the Job's
// activeDeadlineSeconds — which takes the terminal `agentExit` event with it, so
// downstream sees a run that simply stops. The controller sets this below the Job's
// window so the supervisor always terminates the agent first and still reports (#48).
// Unset or non-positive disables it, leaving the Job deadline as the only bound.
enum envDeadlineMs = "AGENT_DEADLINE_MS";
// How far ahead of the Job's activeDeadlineSeconds the supervisor's deadline fires:
// enough to SIGTERM the agent, wait a grace window, SIGKILL it, and flush the event.
enum deadlineMarginMs = 10_000;

// A realtime run: the supervisor keeps the agent CLI up and takes prompts over HTTP until
// the session idles out or is closed. STYLE is `stdin` (one process fed every turn on
// stdin) or `turn` (one process per turn); its presence selects realtime mode. PROMPT is
// the first turn, empty when resuming. NEXT_ARGV is the JSON argv of every turn after a
// session id is known (turn style only). TOKEN is the bearer the controller presents;
// the supervisor removes it from its environment before starting the agent.
enum envRealtimeStyle = "AGENT_REALTIME_STYLE";
enum envRealtimeIdleMs = "AGENT_REALTIME_IDLE_MS";
enum envRealtimeToken = "AGENT_REALTIME_TOKEN";
enum envRealtimePrompt = "AGENT_REALTIME_PROMPT";
enum envRealtimeNextArgv = "AGENT_REALTIME_NEXT_ARGV";
enum envRealtimePort = "AGENT_REALTIME_PORT";
enum defaultRealtimePort = 8090;
// Below Linux's 128 KiB limit on one argv element, which a per-turn prompt becomes.
enum maxRealtimePromptBytes = 100 * 1024;
enum maxQueuedTurns = 16;

// Identity the controller stamps onto the run so every emitted event can be
// traced back to its agent + pod in a workflow. `POD_*` come from the downward
// API; the rest from the resolved Station / AgentDefinition / Agent.
enum envAgentName = "AGENT_NAME";
enum envStationName = "STATION_NAME";
enum envTaskId = "TASK_ID";
enum envPodName = "POD_NAME";
enum envPodNamespace = "POD_NAMESPACE";

/// Model used when a recipe does not specify one.
enum defaultModel = "claude-sonnet-4-6";

/// Workspace the init container clones repos into when none is injected.
enum defaultWorkspace = "/workspace";

/// Cap on bytes of run-pod log copied into status.output, keeping the tail, so
/// the Agent object stays well under etcd's ~1.5 MB per-object limit.
enum envMaxOutputBytes = "MAX_OUTPUT_BYTES";
enum defaultMaxOutputBytes = 256 * 1024;
