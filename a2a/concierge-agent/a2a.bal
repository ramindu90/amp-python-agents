// A2A 1.0 client for the specialist agent. It reads the specialist's agent card (served, and rewritten,
// by the Agent Manager gateway) and always calls <SPECIALIST_A2A_URL>/rpc, then sends one
// SendMessage per hand-off and reads the reply from the returned Task (artifacts, then status message).
// Failures (agent suspended, key revoked, gateway down) come back as a plain sentence, not an error,
// so the concierge keeps chatting and tells the customer the specialist is unavailable.
import ballerina/ai;
import ballerina/http;
import ballerina/log;
import ballerina/uuid;

const A2A_VERSION = "1.0";

isolated string resolvedRpcUrl = "";

isolated function a2aHeaders(SpecialistConfig cfg) returns map<string> {
    map<string> h = {"A2A-Version": A2A_VERSION};
    if cfg.apiKey != "" {
        h[cfg.apiKeyHeader] = cfg.apiKey;
    }
    return h;
}

// Always <url>/rpc. The card is read once for the log only: on Agent Manager Cloud (2026-12) the card
// advertises https://<gw>/<agent-name>/rpc, which returns 404; only the invoke URL's /rpc works.
isolated function rpcUrl(SpecialistConfig cfg) returns string {
    lock {
        if resolvedRpcUrl != "" {
            return resolvedRpcUrl;
        }
    }
    string base = cfg.url.endsWith("/") ? cfg.url.substring(0, cfg.url.length() - 1) : cfg.url;
    string url = base + "/rpc";
    do {
        http:Client c = check new (base, {timeout: 30, httpVersion: http:HTTP_1_1});
        json card = check c->get("/.well-known/agent-card.json", a2aHeaders(cfg));
        string advertised = "";
        json[] ifaces = check (check card.supportedInterfaces).ensureType();
        foreach json i in ifaces {
            json|error binding = i.protocolBinding;
            json|error u = i.url;
            if binding is string && binding.toUpperAscii() == "JSONRPC" && u is string {
                advertised = u;
                break;
            }
        }
        json|error name = card.name;
        log:printInfo("A2A agent card read", specialist = name is string ? name : "?", rpcUrl = url,
                cardRpcUrl = advertised);
    } on fail error e {
        log:printWarn("A2A agent card not readable, using <url>/rpc", 'error = e, rpcUrl = url);
    }
    lock {
        resolvedRpcUrl = url;
    }
    return url;
}

# Hands a request to the specialist agent that owns this kind of case (returns, claims or refunds),
# over the Agent2Agent (A2A) protocol, and returns the specialist's answer. Include every detail the
# specialist needs in one message: the customer's email, the order, policy, bill or return number,
# the item if any, the amount if known, and the reason in the customer's words.
#
# + request - The complete hand-off message for the specialist, in plain English
# + return - The specialist's answer, or a sentence saying the specialist is unavailable
@ai:AgentTool
isolated function askSpecialist(string request) returns string {
    SpecialistConfig? cfg = specialistConfig();
    if cfg is () {
        return "The specialist agent is not configured (SPECIALIST_A2A_URL is not set), so this request can't be handed over.";
    }
    string url = rpcUrl(cfg);
    json payload = {
        jsonrpc: "2.0",
        id: uuid:createType4AsString(),
        method: "SendMessage",
        params: {
            message: {
                messageId: uuid:createType4AsString(),
                role: "ROLE_USER",
                parts: [{text: request}]
            }
        }
    };
    do {
        http:Client c = check new (url, {timeout: 120, httpVersion: http:HTTP_1_1});
        http:Response resp = check c->post("", payload, a2aHeaders(cfg));
        if resp.statusCode >= 300 {
            string body = check resp.getTextPayload();
            log:printWarn("A2A call rejected", status = resp.statusCode, body = body);
            return string `The specialist agent is unavailable right now (HTTP ${resp.statusCode}).`;
        }
        json reply = check resp.getJsonPayload();
        json|error rpcErr = reply.'error;
        if rpcErr is map<json> {
            return string `The specialist agent returned an error: ${(rpcErr["message"] ?: "unknown").toString()}`;
        }
        json result = check reply.result;
        return taskText(result);
    } on fail error e {
        log:printError("A2A call failed", e);
        return "The specialist agent is unavailable right now (it could not be reached).";
    }
}

// SendMessage returns {"task": Task} or {"message": Message} (A2A 1.0); older servers return the Task itself.
isolated function taskText(json result) returns string {
    json subject = result;
    if result is map<json> {
        subject = result["task"] ?: result["message"] ?: result;
    }
    string[] texts = [];
    string state = "";
    if subject is map<json> {
        json status = subject["status"];
        if status is map<json> {
            json s = status["state"];
            state = s is string ? s : "";
        }
        json artifacts = subject["artifacts"];
        if artifacts is json[] {
            foreach json a in artifacts {
                if a is map<json> {
                    collectParts(a["parts"], texts);
                }
            }
        }
        collectParts(subject["parts"], texts);
        if texts.length() == 0 && status is map<json> {
            json m = status["message"];
            if m is map<json> {
                collectParts(m["parts"], texts);
            }
        }
    }
    string answer = texts.length() > 0 ? string:'join("\n", ...texts) : "The specialist accepted the request but sent no text.";
    if state != "" && !state.endsWith("COMPLETED") && !state.endsWith("completed") {
        answer = string `[task state: ${state}] ${answer}`;
    }
    return answer;
}

isolated function collectParts(json parts, string[] texts) {
    if parts !is json[] {
        return;
    }
    foreach json p in parts {
        if p is map<json> {
            json t = p["text"];
            if t is string && t.trim() != "" {
                texts.push(t);
            } else if p["data"] != () {
                texts.push(p["data"].toJsonString());
            }
        }
    }
}
