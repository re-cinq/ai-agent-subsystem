module agentcore.crds.secret_ref;

import agentcore.crds.schema;

struct SecretRef
{
	@optional @Required @Description("Environment variable name to expose the secret as.")
	string name;

	@optional @Required @wire("ref") @Description("Allowlisted secret-store key.")
	string ref_;

	@optional @Pattern(agentSecretNameShape) @MaxLength(253) @Description(
		"The Secret in the run's namespace that holds the key: agent-secrets, or a name that starts with agent-secrets-. Empty means agent-secrets. An entry of resources.secrets or of an Agent's secrets takes it; an MCP server's env does not.")
	string secret;
}

/// The Secret a secrets entry reads when it names none: one per namespace, made by the operator.
enum defaultSecretName = "agent-secrets";

/// `agent-secrets`, or `agent-secrets-` and a suffix that keeps the whole a DNS-1123 subdomain.
enum agentSecretNameShape = `^agent-secrets(-[a-z0-9]([-a-z0-9]*[a-z0-9])?(\.[a-z0-9]([-a-z0-9]*[a-z0-9])?)*)?$`;

/// What Kubernetes allows a Secret's name.
private enum maxSecretNameLength = 253;

/// The Secret `entry` reads its key from.
string secretNameOf(const SecretRef entry) @safe pure nothrow
{
	return entry.secret.length ? entry.secret : defaultSecretName;
}

/// Why `secrets` cannot be mounted, or "": an entry may name only a Secret made for agents,
/// so no AgentDefinition or Agent reaches another Secret of the namespace.
string secretsViolation(const SecretRef[] secrets) @safe
{
	import std.regex : ctRegex, matchFirst;

	static immutable shape = ctRegex!agentSecretNameShape;
	foreach (entry; secrets)
	{
		const name = secretNameOf(entry);
		if (name.length > maxSecretNameLength || matchFirst(name, shape).empty)
			return `secrets entry "` ~ entry.name ~ `" names the Secret "` ~ name
				~ `": a run reads only agent-secrets and Secrets named agent-secrets-<suffix>`;
	}
	return "";
}

@safe unittest
{
	static assert(jsonNameOf!(SecretRef.ref_) == "ref");
}

@safe unittest
{
	import fluent.asserts;

	// An entry that names no Secret reads the namespace's `agent-secrets`.
	secretNameOf(SecretRef("NPM_TOKEN", "npm-token")).should.equal("agent-secrets");
	secretNameOf(SecretRef("NPM_TOKEN", "npm-token", "agent-secrets-acme-shop")).should.equal("agent-secrets-acme-shop");
}

@safe unittest
{
	import fluent.asserts;

	// A run reads only Secrets made for agents: `agent-secrets` and names that start with `agent-secrets-`.
	secretsViolation(null).should.equal("");
	secretsViolation([SecretRef("A", "a"), SecretRef("B", "b", "agent-secrets"), SecretRef("C", "c", "agent-secrets-acme.shop-1f")]).should.equal("");
	[
		secretsViolation([SecretRef("A", "a", "controller-token")]),
		secretsViolation([SecretRef("A", "a", "agent-secretsx")]),
		secretsViolation([SecretRef("A", "a", "agent-secrets-")]),
		secretsViolation([SecretRef("A", "a", "agent-secrets-Acme")]),
		secretsViolation([SecretRef("A", "a", "agent-secrets-a_b")]),
	].should.equal([
		`secrets entry "A" names the Secret "controller-token": a run reads only agent-secrets and Secrets named agent-secrets-<suffix>`,
		`secrets entry "A" names the Secret "agent-secretsx": a run reads only agent-secrets and Secrets named agent-secrets-<suffix>`,
		`secrets entry "A" names the Secret "agent-secrets-": a run reads only agent-secrets and Secrets named agent-secrets-<suffix>`,
		`secrets entry "A" names the Secret "agent-secrets-Acme": a run reads only agent-secrets and Secrets named agent-secrets-<suffix>`,
		`secrets entry "A" names the Secret "agent-secrets-a_b": a run reads only agent-secrets and Secrets named agent-secrets-<suffix>`,
	]);
}

@safe unittest
{
	import fluent.asserts;

	// A Secret name longer than Kubernetes allows is refused too.
	char[] suffix = new char[](250);
	suffix[] = 'a';
	secretsViolation([SecretRef("A", "a", "agent-secrets-" ~ suffix.idup)]).should.not.equal("");
}
