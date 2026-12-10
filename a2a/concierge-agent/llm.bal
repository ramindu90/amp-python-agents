// An ai:ModelProvider for OpenAI-compatible chat completions that works behind the Agent Manager LLM proxy.
//
// Why not ballerinax/ai.openai: the Agent Manager LLM proxy authenticates with an "API-Key" header (and
// "Authorization" must stay empty), while ai.openai always sends "Authorization: Bearer <key>" and has no
// custom-header option. This provider sends either header, and records the same GenAI chat span
// (ai.observe) so LLM calls still show up in Agent Manager traces with model and token counts.
import ballerina/ai;
import ballerina/ai.observe;
import ballerina/http;
import ballerina/jballerina.java;
import ballerina/lang.runtime;
import ballerina/log;

isolated client class AmpModelProvider {
    *ai:ModelProvider;

    private final http:Client llm;
    private final string model;
    private final readonly & map<string> headers;

    isolated function init(LlmConfig cfg) returns error? {
        self.llm = check new (cfg.url, {timeout: 120, httpVersion: http:HTTP_1_1});
        self.model = cfg.model;
        self.headers = cfg.mode == "amp"
            ? {"API-Key": cfg.key, "Authorization": ""}
            : {"Authorization": "Bearer " + cfg.key};
    }

    isolated remote function chat(ai:ChatMessage[]|ai:ChatUserMessage messages, ai:ChatCompletionFunctions[] tools = [],
            string? stop = ()) returns ai:ChatAssistantMessage|ai:Error {
        observe:ChatSpan span = observe:createChatSpan(self.model);
        span.addProvider("openai");
        json[] reqMessages = [];
        do {
            reqMessages = check toRequestMessages(messages);
        } on fail error e {
            ai:Error err = error ai:Error("Could not build the chat request", e);
            span.close(err);
            return err;
        }
        span.addInputMessages(reqMessages);

        map<json> body = {model: self.model, messages: reqMessages, temperature: 0};
        if stop is string {
            body["stop"] = stop;
        }
        if tools.length() > 0 {
            json[] toolDefs = [];
            foreach ai:ChatCompletionFunctions f in tools {
                map<json> def = {"type": "function"};
                def["function"] = {name: f.name, description: f.description, parameters: f.parameters ?: {}};
                toolDefs.push(def);
            }
            body["tools"] = toolDefs;
            span.addTools(toolDefs);
        }

        // Agent Manager Cloud's LLM gateway (envoy) answers some calls with a 503 "upstream connect error ...
        // connection termination" within ~5 ms while the next call goes through (2026-12-10). The OpenAI SDKs
        // retry 502/503/504 by default, so the Python agents never notice; do the same here.
        json|error resp = error("not called");
        foreach int attempt in 1 ... LLM_ATTEMPTS {
            resp = self.llm->post("/chat/completions", body, self.headers);
            if resp !is error || attempt == LLM_ATTEMPTS || !isRetryable(resp) {
                break;
            }
            log:printWarn("LLM call failed, retrying", attempt = attempt, 'error = resp);
            runtime:sleep(<decimal>attempt * 0.5d);
        }
        if resp is error {
            ai:Error err = error ai:LlmConnectionError("Error while connecting to the model", resp);
            log:printError("LLM call failed", err);
            span.close(err);
            return err;
        }
        do {
            json[] choices = check (check resp.choices).ensureType();
            if choices.length() == 0 {
                return error ai:LlmInvalidResponseError("Empty response from the model");
            }
            map<json> msg = check (check choices[0].message).ensureType();
            ai:ChatAssistantMessage out = {role: ai:ASSISTANT};
            json content = msg["content"];
            out.content = content is string ? content : ();
            json toolCalls = msg["tool_calls"];
            if toolCalls is json[] && toolCalls.length() > 0 {
                ai:FunctionCall[] calls = [];
                foreach json tc in toolCalls {
                    map<json> fnObj = check (check tc.'function).ensureType();
                    string argText = check fnObj["arguments"].ensureType();
                    json args = argText.trim() == "" ? {} : check argText.fromJsonString();
                    calls.push({id: check tc.id, name: check fnObj["name"].ensureType(), arguments: check args.cloneWithType()});
                }
                out.toolCalls = calls;
            }
            json|error id = resp.id;
            if id is string {
                span.addResponseId(id);
            }
            json|error usage = resp.usage;
            if usage is map<json> {
                json pt = usage["prompt_tokens"];
                json ct = usage["completion_tokens"];
                if pt is int {
                    span.addInputTokenCount(pt);
                }
                if ct is int {
                    span.addOutputTokenCount(ct);
                }
            }
            json|error finish = choices[0].finish_reason;
            if finish is string {
                span.addFinishReason(finish);
            }
            span.addOutputMessages(out.toJson());
            span.addOutputType(observe:TEXT);
            span.close();
            return out;
        } on fail error e {
            ai:Error err = e is ai:Error ? e : error ai:LlmInvalidResponseError("Unexpected response from the model", e);
            span.close(err);
            return err;
        }
    }

    // ai:ModelProvider requires a dependently typed generate(), which Ballerina only allows as an external
    // function; ai:Agent never calls it. Backed by a ~1 KB class that returns an error (native/).
    isolated remote function generate(ai:Prompt prompt, typedesc<anydata> td = <>) returns td|ai:Error = @java:Method {
        'class: "demo.amp.UnsupportedGenerator"
    } external;
}

const LLM_ATTEMPTS = 4;

// Gateway 502/503/504 and dropped connections are retried; 4xx (bad key, bad request, rate limit) are not.
isolated function isRetryable(error e) returns boolean {
    if e is http:ApplicationResponseError {
        int status = e.detail().statusCode;
        return status == 502 || status == 503 || status == 504;
    }
    return e is http:ClientConnectorError || e is http:IdleTimeoutError;
}

isolated function promptText(string|ai:Prompt content) returns string {
    if content is string {
        return content;
    }
    string s = content.strings[0];
    foreach int i in 0 ..< content.insertions.length() {
        anydata ins = content.insertions[i];
        s += (ins is string ? ins : ins.toString()) + content.strings[i + 1];
    }
    return s;
}

isolated function toRequestMessages(ai:ChatMessage[]|ai:ChatUserMessage messages) returns json[]|error {
    ai:ChatMessage[] list = [];
    if messages is ai:ChatUserMessage {
        list.push(messages);
    } else {
        list = messages;
    }
    json[] out = [];
    map<int> callCounts = {};
    map<int> resultCounts = {};
    foreach ai:ChatMessage m in list {
        if m is ai:ChatSystemMessage {
            out.push({role: "system", content: promptText(m.content)});
        } else if m is ai:ChatUserMessage {
            out.push({role: "user", content: promptText(m.content)});
        } else if m is ai:ChatAssistantMessage {
            ai:FunctionCall[] calls = m.toolCalls ?: [];
            if calls.length() == 0 {
                out.push({role: "assistant", content: m.content});
            } else {
                json[] tcs = [];
                foreach ai:FunctionCall c in calls {
                    tcs.push({id: c?.id ?: nextCallId(c.name, callCounts), "type": "function",
                        "function": {name: c.name, arguments: (c.arguments ?: {}).toJsonString()}});
                }
                out.push({role: "assistant", content: m.content, tool_calls: tcs});
            }
        } else if m is ai:ChatFunctionMessage {
            out.push({role: "tool", content: m.content ?: "", tool_call_id: m?.id ?: nextCallId(m.name, resultCounts)});
        }
    }
    return out;
}

isolated function nextCallId(string name, map<int> counts) returns string {
    int n = (counts[name] ?: 0) + 1;
    counts[name] = n;
    return string `call_${name}_${n}`;
}
