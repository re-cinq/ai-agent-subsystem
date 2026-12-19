module agentcore.vendors.pi.mcp;

import std.json : JSONOptions, JSONValue;

import agentcore.crds.enums : McpTransport;
import agentcore.crds.mcp_server : McpServer, headerCredentials, stdioLaunch;

/// The recipe's `mcp_servers` as pi's `mcpServers` object. A header value is a `${NAME}`
/// reference pi expands from the pod env where the controller injects the resolved
/// secret, so the credential never reaches disk. `exposure: direct` declares the tools
/// to the model like built-ins (pi's default, codemode, hides them behind its scripting tool).
string piMcpServersJson(in McpServer[] servers) @safe
{
	JSONValue[string] byName;
	foreach (server; servers)
		byName[server.name] = JSONValue(entryOf(server));
	return JSONValue(byName).toString(JSONOptions.doNotEscapeSlashes);
}

private JSONValue[string] entryOf(in McpServer server) @safe
{
	JSONValue[string] entry;
	final switch (server.transport) with (McpTransport)
	{
	case http:
	case sse:
		entry["url"] = server.url;
		break;
	case stdio:
		const argv = stdioLaunch(server);
		entry["command"] = argv[0];
		if (argv.length > 1)
			entry["args"] = JSONValue(argv[1 .. $]);
		break;
	}
	JSONValue[string] headers;
	foreach (header; headerCredentials(server))
		headers[header.name] = JSONValue("${" ~ header.envVar ~ "}");
	if (headers.length)
		entry["headers"] = JSONValue(headers);
	entry["exposure"] = "direct";
	return entry;
}

version (unittest)
{
	import std.json : parseJSON;

	import fluent.asserts;

	import agentcore.crds.mcp_server : McpHeader;
}

@safe unittest // direct-exposed url entries with ${ENV} header refs for http servers, command and args for stdio
{
	const json = parseJSON(piMcpServersJson([
		McpServer("tools", McpTransport.http, "", null, "https://tools-mcp/mcp", "tools-mcp-auth"),
		McpServer("docs", McpTransport.http, "", null, "https://docs/mcp", "", [McpHeader("X-Api-Key", "k")]),
		McpServer("local", McpTransport.stdio, "npx", ["-y", "mcp-local"], "", ""),
	]));

	json.should.equal(parseJSON(`{
		"tools": {"url": "https://tools-mcp/mcp", "headers": {"Authorization": "${TOOLS_MCP_AUTH}"}, "exposure": "direct"},
		"docs": {"url": "https://docs/mcp", "headers": {"X-Api-Key": "${MCP_DOCS_X_API_KEY}"}, "exposure": "direct"},
		"local": {"command": "npx", "args": ["-y", "mcp-local"], "exposure": "direct"}
	}`));
}
