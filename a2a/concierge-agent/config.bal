// Environment-driven configuration. Nothing is required at startup: the pod must come up before
// Agent Manager attaches the LLM / MCP configurations, so /health reports what is missing instead.
//
// Agent Manager injects every attached LLM provider and MCP proxy as <PREFIX>_URL + <PREFIX>_API_KEY
// (the prefix depends on where it was attached). Explicit names win; otherwise the pairs are discovered
// the same way as in amp-python-agents: a *_URL ending in /mcp is the MCP proxy, any other *_URL with a
// sibling *_API_KEY is the LLM proxy. SPECIALIST_* and AMP_* variables are never treated as LLM/MCP.
import ballerina/os;

type LlmConfig record {|
    string url;
    string key;
    // "amp" = Agent Manager LLM proxy (API-Key header); "openai" = direct (Authorization: Bearer).
    string mode;
    string model;
|};

type McpConfig record {|
    string url;
    string apiKey;
    string apiKeyHeader;
    // "apikey" | "oauth" (AgentID client_credentials) | "none"
    string auth;
|};

type SpecialistConfig record {|
    string url;
    string apiKey;
    string apiKeyHeader;
|};

isolated function env(string name, string default = "") returns string {
    string v = os:getEnv(name).trim();
    return v == "" ? default : v;
}

isolated function isMcpUrl(string url) returns boolean {
    foreach string u in re `,`.split(url) {
        string t = u.trim();
        if t.endsWith("/mcp") || t.endsWith("/mcp/") {
            return true;
        }
    }
    return false;
}

isolated function injectedPairs() returns [string, string, string][] {
    [string, string, string][] pairs = [];
    map<string> all = os:listEnv();
    foreach string name in all.keys().sort() {
        if !name.endsWith("_URL") || name.startsWith("AMP_") || name.startsWith("SPECIALIST_")
                || name.startsWith("BAL_") || name.startsWith("OTEL_") {
            continue;
        }
        string url = all.get(name).trim();
        if url == "" {
            continue;
        }
        string prefix = name.substring(0, name.length() - 4);
        pairs.push([prefix, url, (all[prefix + "_API_KEY"] ?: "").trim()]);
    }
    return pairs;
}

isolated function llmConfig() returns LlmConfig? {
    string model = env("OPENAI_MODEL", "gpt-4o-mini");
    string url = env("LLM_PROVIDER_URL");
    string key = env("LLM_PROVIDER_KEY");
    if url == "" || key == "" {
        foreach [string, string, string] [_, u, k] in injectedPairs() {
            if k != "" && !isMcpUrl(u) {
                url = u;
                key = k;
                break;
            }
        }
    }
    if url != "" && key != "" {
        return {url, key, mode: "amp", model};
    }
    string openAiKey = env("OPENAI_API_KEY");
    if openAiKey != "" {
        return {url: env("OPENAI_BASE_URL", "https://api.openai.com/v1"), key: openAiKey, mode: "openai", model};
    }
    return ();
}

isolated function mcpConfig() returns McpConfig? {
    string url = env("MCP_URL");
    string key = env("MCP_API_KEY");
    if url == "" {
        foreach [string, string, string] [_, u, k] in injectedPairs() {
            if isMcpUrl(u) {
                url = u;
                key = k;
                break;
            }
        }
    }
    if url == "" {
        return ();
    }
    string mode = env("MCP_AUTH", "auto").toLowerAscii();
    if mode != "apikey" && mode != "oauth" && mode != "none" {
        mode = key != "" ? "apikey" : (agentIdReady() ? "oauth" : "none");
    }
    // Agent Manager MCP proxies default to X-API-Key; Devant uses api-key.
    return {url, apiKey: key, apiKeyHeader: env("MCP_API_KEY_HEADER", "X-API-Key"), auth: mode};
}

isolated function specialistConfig() returns SpecialistConfig? {
    string url = env("SPECIALIST_A2A_URL");
    if url == "" {
        return ();
    }
    return {url, apiKey: env("SPECIALIST_A2A_API_KEY"), apiKeyHeader: env("SPECIALIST_A2A_API_KEY_HEADER", "X-API-Key")};
}

// AgentID: injected into every platform-hosted agent (fixed names).
isolated function agentIdReady() returns boolean =>
    env("AMP_AGENTID_CLIENT_ID") != "" && env("AMP_AGENTID_CLIENT_SECRET") != "" && env("AMP_AGENTID_TOKEN_ENDPOINT") != "";

isolated function scenarioId() returns string => env("SCENARIO", "retail").toLowerAscii();
