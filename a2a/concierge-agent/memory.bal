import ballerina/ai;

// Chat history per session that never starts in the middle of a tool call.
//
// ai:Agent's default memory (ai:ShortTermMemory over a 10-message store) trims the oldest message one
// at a time. In a longer chat (look up orders, search, place an order, then a return) that can drop an
// assistant message with tool_calls but keep the tool result after it, and OpenAI then rejects every
// later call in the session with 400 "messages with role 'tool' must be a response to a preceeding
// message with 'tool_calls'" (the concierge answers 500 "Unable to obtain valid answer from the agent").
// This keeps more history and, on every read, drops whatever precedes the oldest user message.
const int MEMORY_SIZE = 40;

isolated class TurnSafeMemory {
    *ai:Memory;

    private final ai:ShortTermMemory inner;

    isolated function init() returns error? {
        self.inner = check new (check new ai:InMemoryShortTermMemoryStore(MEMORY_SIZE));
    }

    public isolated function get(string sessionId) returns ai:ChatMessage[]|ai:MemoryError {
        ai:ChatMessage[] messages = check self.inner.get(sessionId);
        ai:ChatMessage[] kept = [];
        boolean started = false;
        foreach ai:ChatMessage message in messages {
            if message is ai:ChatSystemMessage {
                kept.push(message);
            } else if started || message is ai:ChatUserMessage {
                started = true;
                kept.push(message);
            }
        }
        return kept;
    }

    public isolated function update(string sessionId, ai:ChatMessage|ai:ChatMessage[] message) returns ai:MemoryError? {
        return self.inner.update(sessionId, message);
    }

    public isolated function delete(string sessionId) returns ai:MemoryError? {
        return self.inner.delete(sessionId);
    }
}
