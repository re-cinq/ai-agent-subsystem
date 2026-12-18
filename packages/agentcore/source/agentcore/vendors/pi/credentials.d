module agentcore.vendors.pi.credentials;

import std.algorithm.iteration : map;
import std.algorithm.searching : any;
import std.array : array, empty;
import std.string : indexOf;
import std.uni : toLower;

import agentcore.core.env : anthropicFoundryApiKeyKey, azureOpenAiApiKeyKey;
import agentcore.core.vendor : routedModel, Vendor, vendorOf;
import agentcore.crds.agent_resources : AgentResources, declaresEnvName;

private string providerOf(string model) @safe pure
{
	const routed = routedModel(model, "pi");
	const providerEnd = routed.indexOf('/');
	return providerEnd < 0 ? "" : routed[0 .. providerEnd].toLower;
}

/// Env var names pi accepts for the model's provider credential, the conventional name first.
/// Copied from pi v1.10.0 `packages/ai/src/env-api-keys.ts` (`getApiKeyEnvVars`); re-read it
/// when `piCliVersion` is raised. Providers that authenticate another way (google-vertex,
/// amazon-bedrock, custom models.json ones) and ids without a provider yield `[]`.
string[] piKeyEnvs(string model) @safe pure
{
	switch (providerOf(model))
	{
		case "anthropic":                     return ["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_OAUTH_TOKEN"];
		case "github-copilot":                return ["COPILOT_GITHUB_TOKEN"];
		case "ant-ling":                      return ["ANT_LING_API_KEY"];
		case "qwen-token-plan":               return ["QWEN_TOKEN_PLAN_TEAM_API_KEY", "QWEN_TOKEN_PLAN_API_KEY"];
		case "qwen-token-plan-cn":            return ["QWEN_TOKEN_PLAN_TEAM_CN_API_KEY", "QWEN_TOKEN_PLAN_CN_API_KEY"];
		case "qwen-token-plan-individual":    return ["QWEN_TOKEN_PLAN_INDIVIDUAL_API_KEY", "QWEN_TOKEN_PLAN_API_KEY"];
		case "qwen-token-plan-individual-cn": return ["QWEN_TOKEN_PLAN_INDIVIDUAL_CN_API_KEY", "QWEN_TOKEN_PLAN_CN_API_KEY"];
		case "openai":                        return ["OPENAI_API_KEY"];
		case "azure":                         return [azureOpenAiApiKeyKey];
		case "nvidia":                        return ["NVIDIA_API_KEY"];
		case "deepseek":                      return ["DEEPSEEK_API_KEY"];
		case "google":                        return ["GEMINI_API_KEY"];
		case "groq":                          return ["GROQ_API_KEY"];
		case "cerebras":                      return ["CEREBRAS_API_KEY"];
		case "xai":                           return ["XAI_API_KEY"];
		case "typesafe":                      return ["TYPESAFE_API_KEY"];
		case "radius":                        return ["RADIUS_API_KEY"];
		case "openrouter":                    return ["OPENROUTER_API_KEY"];
		case "vercel-ai-gateway":             return ["AI_GATEWAY_API_KEY"];
		case "zai":                           return ["ZAI_API_KEY"];
		case "zai-coding-cn":                 return ["ZAI_CODING_CN_API_KEY"];
		case "mistral":                       return ["MISTRAL_API_KEY"];
		case "minimax":                       return ["MINIMAX_API_KEY"];
		case "minimax-cn":                    return ["MINIMAX_CN_API_KEY"];
		case "moonshotai":                    return ["MOONSHOT_API_KEY"];
		case "moonshotai-cn":                 return ["MOONSHOT_API_KEY"];
		case "huggingface":                   return ["HF_TOKEN"];
		case "fireworks":                     return ["FIREWORKS_API_KEY"];
		case "together":                      return ["TOGETHER_API_KEY"];
		case "baseten":                       return ["BASETEN_API_KEY"];
		case "opencode":                      return ["OPENCODE_API_KEY"];
		case "opencode-go":                   return ["OPENCODE_API_KEY"];
		case "kimi-coding":                   return ["KIMI_API_KEY"];
		case "meta":                          return ["META_API_KEY"];
		case "cloudflare-workers-ai":         return ["CLOUDFLARE_API_KEY"];
		case "cloudflare-ai-gateway":         return ["CLOUDFLARE_API_KEY"];
		case "xiaomi":                        return ["XIAOMI_API_KEY"];
		case "xiaomi-token-plan-cn":          return ["XIAOMI_TOKEN_PLAN_CN_API_KEY"];
		case "xiaomi-token-plan-ams":         return ["XIAOMI_TOKEN_PLAN_AMS_API_KEY"];
		case "xiaomi-token-plan-sgp":         return ["XIAOMI_TOKEN_PLAN_SGP_API_KEY"];
		default: return [];
	}
}

/// The agent-secrets key a pi model's provider authenticates with on a Foundry cluster, or "" when the
/// switch does not move that provider.
string foundryKeyEnv(string model) @safe pure
{
	switch (providerOf(model))
	{
		case "anthropic": return anthropicFoundryApiKeyKey;
		case "openai":    return azureOpenAiApiKeyKey;
		default: return "";
	}
}

/// Why a pi run cannot authenticate: no key its model's provider accepts is set by a
/// `resources.secrets` or `resources.env` entry (pi reads its key only from the pod env).
/// "" for a non-pi model, a provider without a known key, or a key that is set. The key the
/// cluster's Foundry switch uses for the provider is accepted as an alternative, because the
/// controller cannot see `AGENT_PROVIDER` (it lives in agent-secrets).
string piCredentialViolation(string model, in AgentResources resources) @safe
{
	if (vendorOf(model) != Vendor.pi)
		return "";

	const keys = piKeyEnvs(model);
	if (keys.empty)
		return "";

	const acceptedKeys = keys ~ foundryKeyEnv(model);
	if (acceptedKeys.any!(key => !key.empty && resources.declaresEnvName(key)))
		return "";

	return "pi model " ~ model ~ " needs a resources.secrets entry named " ~ keys[0];
}

version (unittest) import fluent.asserts;

@safe unittest // anthropic lists three envs, openrouter keeps slashes, case is ignored, keyless providers and no provider give none
{
	const models = [
		"pi/anthropic/claude-sonnet-4-6",
		"pi/openrouter/qwen/qwen3-coder",
		"pi/google/gemini-3.1-pro",
		"PI/OpenAI/gpt-5",
		"pi/moonshotai-cn/kimi-k2",
		"pi/google-vertex/gemini-3.1-pro",
		"pi/amazon-bedrock/claude",
		"pi",
	];

	models.map!(model => piKeyEnvs(model)).array.should.equal([
		["ANTHROPIC_API_KEY", "ANTHROPIC_AUTH_TOKEN", "ANTHROPIC_OAUTH_TOKEN"],
		["OPENROUTER_API_KEY"],
		["GEMINI_API_KEY"],
		["OPENAI_API_KEY"],
		["MOONSHOT_API_KEY"],
		[],
		[],
		[],
	]);
}

@safe unittest // names the missing resources.secrets entry unless any accepted key is a secret or env entry, and stays silent for keyless providers and non-pi models
{
	import agentcore.crds.env_var : EnvVar;
	import agentcore.crds.secret_ref : SecretRef;

	AgentResources withSecret(string name)
	{
		AgentResources resources;
		resources.secrets = [SecretRef(name, "key")];
		return resources;
	}

	AgentResources withEnv(string name)
	{
		AgentResources resources;
		resources.env = [EnvVar(name, "value")];
		return resources;
	}

	const anthropic = "pi/anthropic/claude-sonnet-4-6";
	const openrouter = "pi/openrouter/qwen/qwen3-coder";

	[
		piCredentialViolation(anthropic, AgentResources.init),
		piCredentialViolation(anthropic, withSecret("ANTHROPIC_API_KEY")),
		piCredentialViolation(anthropic, withSecret("ANTHROPIC_OAUTH_TOKEN")),
		piCredentialViolation(openrouter, withEnv("OPENROUTER_API_KEY")),
		piCredentialViolation(openrouter, withSecret("OPENAI_API_KEY")),
		piCredentialViolation("pi/amazon-bedrock/claude", AgentResources.init),
		piCredentialViolation("claude-sonnet-4-6", AgentResources.init),
	].should.equal([
		"pi model pi/anthropic/claude-sonnet-4-6 needs a resources.secrets entry named ANTHROPIC_API_KEY",
		"",
		"",
		"",
		"pi model pi/openrouter/qwen/qwen3-coder needs a resources.secrets entry named OPENROUTER_API_KEY",
		"",
		"",
	]);
}

@safe unittest // a pi/anthropic model with only ANTHROPIC_FOUNDRY_API_KEY and a pi/openai model with only AZURE_OPENAI_API_KEY pass the key check
{
	import agentcore.crds.secret_ref : SecretRef;

	AgentResources withSecret(string name)
	{
		AgentResources resources;
		resources.secrets = [SecretRef(name, "key")];
		return resources;
	}

	[
		piCredentialViolation("pi/anthropic/claude-sonnet-4-6", withSecret("ANTHROPIC_FOUNDRY_API_KEY")),
		piCredentialViolation("pi/openai/gpt-5", withSecret("AZURE_OPENAI_API_KEY")),
	].should.equal(["", ""]);
}
