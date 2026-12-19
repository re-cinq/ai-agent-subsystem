module agentcore.tools.initcontext;

import agentcore.crds.input_file : InputFile;
import agentcore.crds.mcp_server : McpServer;
import agentcore.crds.repo_ref : RepoRef;

/// What the init container provisions, built from the env the controller injects
/// (see `agentcore.core.env`). The repos come from the recipe's `resources.repos`, the
/// model decides whether the Claude CLI is installed, and the workspace is where
/// repos are cloned.
struct InitContext
{
	string model;
	/// The agent CLI version to install (`AGENT_CLI_VERSION`). Empty ⇒ the compiled one.
	string cliVersion;
	RepoRef[] repos;
	string workspaceDir;
	/// The git-credential broker (`AGENT_GIT_CREDENTIAL_URL`). Set ⇒ each clone's
	/// credential helper asks it for a token scoped to that repo at the moment git
	/// authenticates, rather than reading a token minted at launch.
	string gitCredentialUrl;
	/// Set when a courier pushes the run's work (`AGENT_DELIVERY`): the clone then keeps
	/// no push auth, so the agent sharing the workspace finds no token in it.
	bool courierDelivers;
	/// Recipe `resources.skills` names — the SkillsTool fetches each from `skillsSource`
	/// into the run's `$HOME/.claude/skills`.
	string[] skills;
	/// Recipe `resources.skillsSource` — the registry base URL skills + settings are
	/// fetched from. Empty ⇒ no fetch (repo-own skills still stage).
	string skillsSource;
	/// Set when the controller injected a credential for the registry
	/// (`AGENT_SKILLS_AUTHORIZATION`): each skill download then sends it.
	bool skillsAuthorized;
	/// Recipe `resources.conversation` — a previous run to continue. The
	/// ConversationTool restores its state into the vendor's stateDir before the agent
	/// starts. Empty id ⇒ fresh conversation.
	string conversationSource;
	string conversationId;
	/// The vendor's state directory, relative to $HOME (e.g. `.claude/projects`).
	/// Empty ⇒ this vendor cannot continue a run, so no restore is attempted.
	string conversationStateDir;
	/// Name of the env var holding the registry's Authorization header (the injected
	/// secret key). Empty ⇒ unauthenticated fetch, like the skills registry.
	string conversationAuthEnv;
	/// The credential's VALUE, resolved by the init via getenv. The variable it came
	/// from is named after a Kubernetes secret key, so a shell cannot read it — see
	/// ConversationTool.steps.
	string conversationAuth;
	/// The run's `files` (`AGENT_FILES`) — the FilesTool downloads each into the
	/// workspace after the clones.
	InputFile[] files;
	/// Each file's header block, index-aligned with `files` and resolved by the init via
	/// getenv for the same reason as `conversationAuth`. Empty for a file without
	/// `headers_secret`.
	string[] fileHeaders;
	/// The recipe's `mcp_servers` (`AGENT_MCP_SERVERS`), for a vendor whose CLI reads
	/// them from a settings file the init has to write. Carries secret NAMES only.
	McpServer[] mcpServers;
	/// The recipe's `max_turns` (`AGENT_MAX_TURNS`); 0 means no cap.
	int maxTurns;
}
