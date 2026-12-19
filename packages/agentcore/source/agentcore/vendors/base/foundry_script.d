module agentcore.vendors.base.foundry_script;

import agentcore.core.env : azureOpenAiApiKeyHeaderKey, envProvider, foundryProvider, unsupportedProviderMessage;

/// The bash lines every Foundry provider step opens with: exit quietly when the cluster
/// names no `AGENT_PROVIDER`, fail with the supported list when it names another.
string foundryProviderGuard() @safe pure
{
	return `[ -n "${` ~ envProvider ~ `:-}" ] || exit 0
[ "$` ~ envProvider ~ `" = "` ~ foundryProvider ~ `" ] || {
  echo "` ~ unsupportedProviderMessage("$" ~ envProvider) ~ `" >&2
  exit 1
}`;
}

/// The bash lines that read `AZURE_OPENAI_API_KEY_HEADER` into `$key_header` and fail,
/// without printing the value, when it is not an HTTP header name.
string azureKeyHeaderGuard() @safe pure
{
	return `key_header="${` ~ azureOpenAiApiKeyHeaderKey ~ `:-}"
case "$key_header" in
  *[!A-Za-z0-9_-]*)
    echo "` ~ azureOpenAiApiKeyHeaderKey ~ ` in agent-secrets is not an HTTP header name" >&2
    exit 1
    ;;
esac`;
}
