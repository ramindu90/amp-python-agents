# A2A pair: WSO2 Integrator chat agent + Python A2A specialist

Two agents that work together through Agent Manager, for every industry pack (`SCENARIO` = `retail`,
`insurance`, `energy` or `tax`):

- `concierge-agent/`: the customer-facing **Chat Agent**, built with **WSO2 Integrator (Ballerina
  2201.13.4)**. It answers from the pack's MCP tools and hands returns, claims and refunds to the
  specialist over **A2A 1.0**.
- `specialist-agent/`: the **A2A Agent** in Python (official `a2a-sdk`, LangGraph) that owns those cases,
  with its own, different tool allowlist.

These folders are copies. The source, full runbook and troubleshooting table are in the WSO2 demo
platform repository, `features/agent-manager/integrator-a2a/` (README.md there); refresh these copies
with its `sync-to-amp-python-agents.sh`.

## Agent Manager settings (retail)

**Add Agent → Platform-Hosted Agent → Source Code**, repository
`https://github.com/ramindu90/amp-python-agents`, branch `main`. Deploy the specialist first.

| | `nordvik-returns-agent` | `nordvik-shopping-assistant` |
|---|---|---|
| Project Path | `a2a/specialist-agent` | `a2a/concierge-agent` |
| Build | Python 3.12, start command `python main.py` | Ballerina (version from `Ballerina.toml`) |
| Auto instrumentation | on | on |
| Agent type | **A2A Agent**, port **9099** | **Chat Agent**, port 8000, `/chat` |
| Environment variables | `SCENARIO=retail`, `MCP_AUTH=oauth` | `SCENARIO=retail`, `MCP_AUTH=oauth`, `SPECIALIST_A2A_URL=<returns agent invoke URL>`, `SPECIALIST_A2A_API_KEY=<its API key>` (secret) |
| LLM / MCP | `retail-openai` / `retail-mcp` | `retail-openai` / `retail-mcp` |
| Other | Endpoint Authentication = API key; that key is the concierge's `SPECIALIST_A2A_API_KEY` | |

`retail-mcp` runs with Security = OAuth (AgentID): one scope per tool (`orders`, `shop`, `returns`,
`back_office`), role `nordvik-returns-agent-role` (orders, returns) on the specialist and
`nordvik-shopping-assistant-role` (orders, shop) on the concierge, here through the group
`customer-facing-agents`. With an API-key MCP proxy, leave `MCP_AUTH` out.

## Test (Try It on the concierge)

1. "Hi, my email is sam@gmail.com. What did I order recently?"
2. "Do you have the Linen Shirt in white, size M?"
3. "The t-shirt from order NV-1042 is the wrong colour, I want to return it." (hand-off over A2A, automatic refund)
4. "The camel wool coat from NV-1057 has a torn seam, I want my money back." (over €100: review)
5. "Can I also return the linen shirt from order NV-0988?" (refused, already returned)

Each item can be returned once; restart `retailmcp` on Devant to reset the demo data.
