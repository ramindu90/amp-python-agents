// Concierge (front-door) chat agent built with WSO2 Integrator (Ballerina), for WSO2 Agent Manager.
// Agent Manager "Chat Agent" contract: POST /chat {session_id, message} -> {response}, GET /health, port 8000.
// The scenario (retail, insurance, energy, tax) picks the brand, prompt and permitted MCP tools; requests
// the concierge may not handle itself go to the specialist agent over A2A (askSpecialist, a2a.bal).
import ballerina/ai;
import ballerina/http;
import ballerina/log;
// Agent Manager tracing for platform-hosted Ballerina 2201.13.x agents (auto instrumentation).
import ballerinax/amp as _;

type ChatRequest record {
    string session_id = "default";
    string message;
};

type ChatResponse record {|
    string response;
    string session_id;
|};

type Scenario record {
    string id;
    string brand;
    record {
        string name;
        string displayName;
        string role;
        string instructions;
        string[] tools;
    } concierge;
    record {
        string displayName;
    } specialist;
};

isolated ai:Agent? agentCache = ();
isolated string[] toolNamesCache = [];
isolated string lastError = "";

isolated function scenario() returns Scenario|error {
    string id = scenarioId();
    string? raw = SCENARIOS[id];
    if raw is () {
        return error(string `Unknown SCENARIO "${id}". Known: ${string:'join(", ", ...SCENARIOS.keys())}`);
    }
    return (check raw.fromJsonString()).cloneWithType();
}

isolated function getAgent() returns ai:Agent|error {
    lock {
        ai:Agent? a = agentCache;
        if a is ai:Agent {
            return a;
        }
    }
    Scenario sc = check scenario();
    LlmConfig? llm = llmConfig();
    if llm is () {
        return error("No LLM configured: attach an LLM configuration in Agent Manager (or set OPENAI_API_KEY locally) and redeploy.");
    }
    AmpModelProvider model = check new (llm);

    (ai:BaseToolKit|ai:ToolConfig|ai:FunctionTool)[] tools = [];
    string[] names = [];
    McpConfig? mcpCfg = mcpConfig();
    if mcpCfg is McpConfig {
        ScenarioMcpToolKit|error kit = new (mcpCfg, sc.concierge.tools);
        if kit is error {
            // Don't cache: the next /chat retries discovery (e.g. Devant cold start).
            log:printError("MCP tool discovery failed", kit, url = mcpCfg.url);
            return error(string `${sc.brand} system is unreachable (MCP: ${kit.message()})`);
        }
        tools.push(kit);
        names.push(...kit.names());
    }
    string instructions = sc.concierge.instructions;
    if specialistConfig() is SpecialistConfig {
        tools.push(askSpecialist);
        names.push("askSpecialist");
    } else {
        instructions += string ` The ${sc.specialist.displayName} is not connected: if the customer needs it, say this is handled by customer service for now.`;
    }
    ai:Agent agent = check new ({
        systemPrompt: {role: sc.concierge.role, instructions},
        tools,
        model,
        memory: check new TurnSafeMemory(),
        maxIter: 8
    });
    log:printInfo("agent ready", scenario = sc.id, llm = llm.mode, model = llm.model, tools = names);
    lock {
        agentCache = agent;
    }
    lock {
        toolNamesCache = names.clone();
    }
    return agent;
}

service / on new http:Listener(8000) {

    resource function post chat(@http:Payload ChatRequest req) returns ChatResponse|http:ServiceUnavailable|http:InternalServerError {
        ai:Agent|error agent = getAgent();
        if agent is error {
            lock {
                lastError = agent.message();
            }
            return <http:ServiceUnavailable>{body: {response: agent.message(), session_id: req.session_id}};
        }
        string|error reply = agent.run(req.message, req.session_id);
        if reply is error {
            log:printError("agent run failed", reply);
            return <http:InternalServerError>{body: {response: "Sorry, something went wrong: " + reply.message(), session_id: req.session_id}};
        }
        return {response: reply, session_id: req.session_id};
    }

    resource function get health() returns json {
        LlmConfig? llm = llmConfig();
        McpConfig? m = mcpConfig();
        SpecialistConfig? s = specialistConfig();
        string[] tools;
        string err;
        lock {
            tools = toolNamesCache.clone();
        }
        lock {
            err = lastError;
        }
        return {
            status: "UP",
            scenario: scenarioId(),
            llm: llm is () ? "not-configured" : llm.mode,
            mcp_url: m is () ? () : m.url,
            mcp_auth: m is () ? () : m.auth,
            specialist_a2a_url: s is () ? () : s.url,
            agentid: agentIdReady(),
            tools,
            last_error: err == "" ? () : err
        };
    }
}
