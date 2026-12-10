// A generic MCP toolkit: lists the server's tools, keeps only the ones this scenario allows (least
// privilege per agent), and calls them with the header the Agent Manager MCP proxy expects:
//   apikey -> <header>: <key>          (MCP proxy Security = API Key, default header X-API-Key)
//   oauth  -> Authorization: Bearer    (MCP proxy Security = OAuth; token minted with the agent's AgentID)
//   none   -> no header                (local runs straight against the MCP server)
// ai:McpToolKit can't add custom headers, and ballerina/mcp's client drops them on the
// initialized notification, which is why this exists (own minimal client: McpSession).
import ballerina/ai;
import ballerina/http;
import ballerina/log;
import ballerina/mcp;
import ballerina/time;
import ballerina/url;
import ballerina/lang.array;

isolated class ScenarioMcpToolKit {
    *ai:McpBaseToolKit;
    private final McpSession session;
    private final ai:ToolConfig[] & readonly tools;
    private final string[] & readonly toolNames;

    isolated function init(McpConfig cfg, string[] permitted) returns error? {
        self.session = check new (cfg);
        json listedJson = check self.session.request("tools/list", {});
        mcp:ListToolsResult listed = check listedJson.cloneWithType();
        isolated function caller = self.callTool;
        ai:ToolConfig[] selected = [];
        string[] names = [];
        foreach mcp:ToolDefinition t in listed.tools {
            if permitted.length() > 0 && permitted.indexOf(t.name) is () {
                continue;
            }
            selected.push({name: t.name, description: t.description ?: "", parameters: check t.inputSchema.toJson().cloneWithType(), caller});
            names.push(t.name);
        }
        self.tools = selected.cloneReadOnly();
        self.toolNames = names.cloneReadOnly();
        log:printInfo("MCP tools ready", url = cfg.url, auth = cfg.auth, tools = names, offered = listed.tools.length());
    }

    public isolated function callTool(mcp:CallToolParams params) returns mcp:CallToolResult|error {
        json result = check self.session.request("tools/call", check params.cloneWithType());
        return result.cloneWithType();
    }

    public isolated function getTools() returns ai:ToolConfig[] => self.tools;

    isolated function names() returns string[] => self.toolNames;
}

// Minimal MCP Streamable HTTP client. ballerina/mcp 1.3.0-1.5.0 sends the notifications/initialized
// message WITHOUT the per-call headers, so behind an Agent Manager MCP proxy (API key or OAuth) the
// handshake fails with 401. This one sends the auth header on every message, keeps Mcp-Session-Id,
// reads JSON or SSE replies, and re-initializes once when the session is gone (404).
isolated class McpSession {
    private final McpConfig & readonly cfg;
    private final http:Client http;
    private string sessionId = "";
    private string protocolVersion = "";
    private int nextId = 1;

    isolated function init(McpConfig cfg) returns error? {
        self.cfg = cfg.cloneReadOnly();
        self.http = check new (cfg.url, {timeout: 60, httpVersion: http:HTTP_1_1});
        check self.handshake();
    }

    isolated function handshake() returns error? {
        lock {
            self.sessionId = "";
            self.protocolVersion = "";
        }
        json init = check self.send("initialize", {
            protocolVersion: "2025-06-18",
            capabilities: {},
            clientInfo: {name: "concierge-agent", version: "0.1.0"}
        }, false);
        json|error pv = init.protocolVersion;
        lock {
            self.protocolVersion = pv is string ? pv : "2025-06-18";
        }
        _ = check self.send("notifications/initialized", (), true);
    }

    isolated function request(string method, json params) returns json|error {
        json|error r = self.send(method, params, false);
        if r is error && r.message().includes("HTTP 404") {
            check self.handshake();
            return self.send(method, params, false);
        }
        return r;
    }

    isolated function send(string method, json params, boolean notification) returns json|error {
        map<json> msg = {jsonrpc: "2.0", method};
        if params !is () {
            msg["params"] = params;
        }
        int id = 0;
        if !notification {
            lock {
                id = self.nextId;
                self.nextId += 1;
            }
            msg["id"] = id;
        }
        map<string> headers = check authHeaders(self.cfg);
        headers["Accept"] = "application/json, text/event-stream";
        lock {
            if self.sessionId != "" {
                headers["Mcp-Session-Id"] = self.sessionId;
            }
            if self.protocolVersion != "" {
                headers["MCP-Protocol-Version"] = self.protocolVersion;
            }
        }
        http:Response resp = check self.http->post("", msg.cloneReadOnly(), headers, "application/json");
        if resp.statusCode >= 300 {
            string body = check resp.getTextPayload();
            return error(string `MCP ${method}: HTTP ${resp.statusCode} ${body.length() > 200 ? body.substring(0, 200) : body}`);
        }
        string|http:HeaderNotFoundError sid = resp.getHeader("Mcp-Session-Id");
        if sid is string && sid != "" {
            lock {
                self.sessionId = sid;
            }
        }
        if notification {
            return ();
        }
        string text = check resp.getTextPayload();
        json reply = check parseReply(text, resp.getContentType(), id);
        json|error err = reply.'error;
        if err is map<json> {
            return error(string `MCP ${method}: ${(err["message"] ?: "error").toString()}`);
        }
        return reply.result;
    }
}

// A reply is plain JSON, or an SSE stream whose data: lines carry JSON-RPC messages.
isolated function parseReply(string text, string contentType, int id) returns json|error {
    if !contentType.toLowerAscii().startsWith("text/event-stream") {
        return text.fromJsonString();
    }
    foreach string line in re `\n`.split(text) {
        string l = line.trim();
        if l.startsWith("data:") {
            json|error m = l.substring(5).trim().fromJsonString();
            if m is map<json> && m["id"] == id {
                return m;
            }
        }
    }
    return error("MCP: no JSON-RPC reply in the event stream");
}

isolated function authHeaders(McpConfig cfg) returns map<string>|error {
    if cfg.auth == "apikey" {
        return {[cfg.apiKeyHeader]: cfg.apiKey};
    }
    if cfg.auth == "oauth" {
        return {"Authorization": "Bearer " + check agentIdToken(cfg.url)};
    }
    return {};
}

// AgentID access token (client_credentials with the agent's own identity), cached until shortly before expiry.
type CachedToken record {|
    string token;
    decimal expiry;
|};

isolated CachedToken tokenCache = {token: "", expiry: 0};

// The token is requested for the MCP URL (RFC 8707 "resource"), like Agent Manager's own samples and the
// Python specialist: the OAuth-secured MCP proxy checks the token's audience.
isolated function agentIdToken(string mcpUrl) returns string|error {
    decimal now = <decimal>time:utcNow()[0];
    lock {
        if tokenCache.token != "" && now < tokenCache.expiry - 30d {
            return tokenCache.token;
        }
    }
    http:Client idp = check new (env("AMP_AGENTID_TOKEN_ENDPOINT"), {httpVersion: http:HTTP_1_1});
    string body = "grant_type=client_credentials";
    string scopes = env("AMP_AGENTID_SCOPES");
    if scopes != "" {
        body += "&scope=" + check url:encode(scopes, "UTF-8");
    }
    string basic = (env("AMP_AGENTID_CLIENT_ID") + ":" + env("AMP_AGENTID_CLIENT_SECRET")).toBytes().toBase64();
    // The documented request (Agent Manager Cloud guide "Use AgentID in platform-hosted agents") has no
    // "resource"; Agent Manager's samples send one. Try with it, and without it if the token endpoint refuses.
    json|error resp = tokenRequest(idp, body + "&resource=" + check url:encode(mcpUrl, "UTF-8"), basic);
    if resp is error {
        log:printWarn("AgentID token request with resource refused, retrying without it", 'error = resp);
        resp = tokenRequest(idp, body, basic);
    }
    if resp is error {
        return resp;
    }
    string token = check resp.access_token;
    json|error exp = resp.expires_in;
    lock {
        tokenCache = {token, expiry: now + (exp is int ? <decimal>exp : 300d)};
    }
    log:printInfo("Minted AgentID access token for the MCP proxy", mcpUrl = mcpUrl, scopes = grantedScopes(resp, token));
    return token;
}

isolated function tokenRequest(http:Client idp, string body, string basic) returns json|error {
    http:Request req = new;
    req.setTextPayload(body, "application/x-www-form-urlencoded");
    req.setHeader("Authorization", "Basic " + basic);
    return idp->post("", req);
}

// The scopes the token carries (the response's "scope", else the JWT's scope/scp claim), for the log only:
// shows whether a role change in Agent Manager reached the token. The token itself is never logged.
isolated function grantedScopes(json resp, string token) returns string {
    json|error sc = resp.scope;
    if sc is string && sc != "" {
        return sc;
    }
    string[] parts = re `\.`.split(token);
    if parts.length() < 2 {
        return "?";
    }
    string p = parts[1];
    while p.length() % 4 != 0 {
        p += "=";
    }
    byte[]|error raw = array:fromBase64(re `-`.replaceAll(re `_`.replaceAll(p, "/"), "+"));
    if raw is error {
        return "?";
    }
    string|error text = string:fromBytes(raw);
    if text is error {
        return "?";
    }
    json|error claims = text.fromJsonString();
    if claims !is map<json> {
        return "?";
    }
    json scp = claims["scope"] ?: claims["scp"];
    if scp is string {
        return scp;
    }
    if scp is json[] {
        return string:'join(" ", ...scp.map(x => x.toString()));
    }
    return "?";
}
