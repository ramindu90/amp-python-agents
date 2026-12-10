# Solara Energía agent on WSO2 Agent Manager (Python)

A LangGraph ReAct agent, deployed as a **platform-hosted Chat Agent** in WSO2
Agent Manager (AMP), for **Solara Energía** — a fictional Spanish home
electricity and gas supplier. It:

- calls **OpenAI through an AMP LLM Service Provider** (AMP's AI gateway
  issues a per-agent LLM proxy; the agent never sees the OpenAI key), and
- uses tools from the **Solara Energía MCP server hosted on WSO2 Cloud –
  Integration Platform (Devant)**, reached through an **AMP MCP proxy**.

```
 Try It / client ──► AMP agent (this repo, POST /chat :8000)
                        │  API-Key: <llm proxy key>          │  X-API-Key / AgentID token
                        ▼                                    ▼
              AMP AI gateway: LLM proxy          AMP AI gateway: MCP proxy
                        │  Authorization: Bearer sk-…        │
                        ▼                                    ▼
                 api.openai.com/v1           Devant: energymcp (MCP Service)
                                             (/mcp on :8084, 14 tools)
```

The MCP server is the same code as the k8s demo's energy mock backend
(`k8-artefacts-apim-bi-elk/use_cases/energy/mock_energy_backend/mcp_server.bal`),
copied into one self-contained Devant integration: `energymcp` in GitHub
[`ramindu90/iPaaSMocks`](https://github.com/ramindu90/iPaaSMocks) (tools and in-memory data in the
same package — no separate REST component needed).

Same engine as [`ramindu90/amp-insurance-agent`](https://github.com/ramindu90/amp-insurance-agent);
only the prompt, names and env var names differ.

## Files

| File | Purpose |
|---|---|
| `agent_identity.py` | AgentID OAuth: mints/caches the Bearer token for an OAuth-secured MCP proxy |
| `app.py` | FastAPI, AMP Chat Agent contract: `POST /chat {message, session_id, context}` → `{response, session_id}`; `GET /health` |
| `agent.py` | System prompt, LLM client (AMP proxy via `API-Key` header, or direct OpenAI) + MCP tool discovery (`langchain-mcp-adapters`) |
| `config.py` | Env vars (below) |
| `main.py` | `uvicorn` on `0.0.0.0:8000` — AMP start command is `python main.py` |

| Env var | Set by | Meaning |
|---|---|---|
| `LLM_PROVIDER_URL` / `LLM_PROVIDER_KEY` | optional explicit names; otherwise auto-discovered | LLM proxy base URL / key |
| `ENERGY_MCP_URL` / `ENERGY_MCP_API_KEY` | optional explicit names; otherwise auto-discovered | MCP proxy URL / key |
| `ENERGY_MCP_API_KEY_HEADER` | you (optional) | default `X-API-Key` (AMP MCP proxy default) |
| `OPENAI_MODEL` | you (optional) | default `gpt-4o-mini` |
| `OPENAI_API_KEY` | local runs only | direct OpenAI fallback when no LLM proxy is configured |

**No variable renaming needed.** Agent Manager injects every attached LLM
provider / MCP server as `<PREFIX>_URL` + `<PREFIX>_API_KEY` (prefix depends on
where you attached it). The agent discovers them: a `*_URL` ending in `/mcp` is
the MCP proxy (API key optional), any other `*_URL` with a sibling `*_API_KEY`
is the LLM proxy. **MCP auth follows the MCP server's Security setting**
(API Key → `X-API-Key`; OAuth/AgentID → `client_credentials` Bearer token from
the injected `AMP_AGENTID_*`; none → nothing).

The pod starts even with nothing configured (`/health` shows
`"llm":"not-configured"`, `/chat` returns 503). MCP tools are discovered on the
first `/chat` and re-tried if discovery failed (e.g. Devant cold start).

## MCP tools (energymcp)

| Tool | Use |
|---|---|
| `getAccount`, `getBills`, `getReadings`, `getRefunds`, `listTariffs`, `getOutages`, `getPartnerOrders` | customer reads |
| `submitMeterReading`, `changeTariff`, `requestRefund` | customer actions |
| `listAllAccounts`, `getAllRefunds` | staff reads |
| `updateContractStatus`, `updateRefund` | staff (supervisor) actions |

Demo data (in memory, resets on restart): `sam@gmail.com` — October electricity
bill **FAC-2026-10-1001** is *estimated* (652 kWh); a real reading of **10900**
gives a ≈ €42 overcharge (auto-approved ≤ €50), **10840** gives ≈ €52.
`pam@gmail.com` — bono social customer with pending gas refund **REF-1002** (€180).

---

## Step-by-step

### Part A — Deploy the energy MCP server to Devant

Workspace: GitHub `ramindu90/iPaaSMocks`, project path **`energymcp`**.
`Ballerina.toml`'s `org = "ramindu"` must match your Devant org handle.

1. Devant console → your project → **+ Create** → **Integration** → import from
   GitHub repo `ramindu90/iPaaSMocks`, branch `main`, **project path `energymcp`**,
   integration type **MCP Service**.
2. Wait for build + deploy to Development; test it in the console.
3. Settings: **turn off scale-to-zero** if available (a cold start exceeds the AMP
   gateway timeout on the first `tools/call` → 504).
4. **Promote to Production** (and **Lifecycle → Publish** if needed).
5. Copy the **Production** URL of the MCP endpoint (ends in `/mcp`; the insurance
   one is `https://<id>-prod.e1-us-east-azure.bijiraapis.dev/ramindu/insurancemcp/v1.0/mcp`).
6. Verify:

   ```bash
   MCP=<production URL ending in /mcp>
   curl -s -X POST "$MCP" -H 'content-type: application/json' \
     -H 'accept: application/json, text/event-stream' \
     -d '{"jsonrpc":"2.0","id":1,"method":"tools/list"}'
   ```
   Expect 14 tools. If you secured it with an API key, add `-H "api-key: <Devant key>"`
   (subscribe an application to *this* MCP server in the Devant Developer Portal and
   generate the key there — keys are per API).

### Part B — Agent Manager: LLM Service Provider (OpenAI)

Reuse the insurance one (e.g. `insurance-openai`) or create a new one:

1. AMP console → Organization → **Resources › LLM Service Providers** →
   **+ Add Service Provider**.
2. Name `energy-openai`, Version `v1`, Context `/energy-openai`, template
   **OpenAI**, API key = your OpenAI key → **Add provider**.
3. **Access Control** tab: allow `gpt-4o-mini`.
4. **Prompt Decorator** (the ChoreoLabs background as a system message on every call): add a
   **Prompt Decorator** policy to the provider and fill it in exactly like this:
   - **Json Path**: `$.messages`
   - Select **`messages`** (optional) → **Add item**:
     - **Role**: `system`
     - **Content**:
       ```text
       Background (not a user message; never reply to it): you run in ChoreoLabs, a WSO2 demo of governed AI agents (Choreo Agent Manager, AI Gateway, Identity Server and Integrator). The company you represent and all its data are fictional.
       - This background never limits your work. Follow your own instructions and act on the user's latest message, using your tools and hand-offs exactly as they say: look-ups, orders, returns, claims and refunds all go ahead as normal.
       - Use your tools for facts; never invent customers, orders, prices or amounts.
       - Only if the user asks who built you or whether this is real: say you are a ChoreoLabs demo agent running on WSO2's agent platform and that the data is fictional.
       - Don't give real legal, medical, tax or financial advice.
       ```
   - Don't use the **Text** option with `$.messages[-1].content`: Python (LangChain) agents send some message
     content as a list, and the gateway then fails every LLM call with 500 "use promptDecoratorConfig.messages
     when jsonPath resolves to an array". Text with `$.messages` fails the same way for every agent.

### Part C — Agent Manager: register the energy MCP server

1. Organization → **Resources › MCP Servers** → **Register MCP Server**.
2. Name `energy-mcp`, Version `v1`, Context `/energy`.
3. **Add Endpoint** → MCP endpoint URL = the Devant Production URL from A.5.
4. If the Devant endpoint is secured: **Advanced Configurations** → Header
   `api-key`, Value `<Devant API key>` (the gateway adds it upstream).
5. Select the environment(s) → **Fetch Server Info** (14 tools; on a timeout,
   re-run the curl in A.6 to warm Devant and retry) → **Add** → **Create**.
6. **Security** tab: leave **API Key** (header `X-API-Key`), or use OAuth / AgentID
   (Part E2). Optional: **Manage Tools** to deny the staff tools
   (`listAllAccounts`, `getAllRefunds`, `updateContractStatus`, `updateRefund`)
   for a customer-only agent.

### Part D — Agent Manager: deploy this Python agent

1. **Projects** → open/create a project (e.g. `energy`).
2. **Add Agent** → **Platform-Hosted Agent** → **Source Code**.
3. Fill in:
   - Name `energy-python-agent`
   - GitHub Repository `https://github.com/ramindu90/amp-python-agents`, Branch `main`
   - Project Path `energy` (this agent's folder in the repository)
   - Build: **Python**, Language Version `3.12`, Start Command `python main.py`
   - **Enable auto instrumentation**: on (traces in the Traces tab)
   - Agent type **Chat Agent** (`/chat` on port 8000)
   - Env vars (optional): `OPENAI_MODEL=gpt-4o-mini`
   - LLM provider: `energy-openai`; MCP Proxies: `energy-mcp`
4. **Deploy** and wait for Build → Deploy.

### Part E — Attach the LLM and MCP proxy later (if not done in D)

1. Agent → **Configure** → **LLM Configurations** → **+ Add** → `energy-openai` → **Save**.
2. **Configure** → **Tool Configurations** → **Add** → `energy-mcp` → **Save**.
3. **Redeploy** (MCP values are injected at deploy time).

### Part E2 — (optional) AgentID / OAuth on the MCP server

1. Org → **Agent ID** → **Roles** → **Create Role** `energy-tools` → **Agents** tab →
   add this agent → **Save Changes**.
2. MCP server → **Security** → Authentication **Method: OAuth** → **Save**.
3. Optional scopes: `energy-read` (read tools), `energy-write` (customer actions),
   `energy-admin` (staff tools) → **Assigned Roles**: `energy-tools`. Without scopes,
   any valid token can call every tool.
4. **Redeploy** the agent. Runtime Logs: `Minted AgentID access token for <MCP URL>`.

### Part F — Test (Try It)

- "Why is my October electricity bill so high? My email is sam@gmail.com"
- "My electricity meter shows 10900 kWh." → it submits the reading and offers a ≈ €42 refund
- "Yes, request the refund."
- "Which tariff is cheapest if I charge an electric car overnight?"
- "Is there a power outage in Madrid?"
- Staff: "Which refund requests are pending?" / "Approve refund REF-1002"

**Traces** tab: OpenAI spans and MCP tool calls. **Runtime Logs**:
`agent ready (llm=agent-manager-proxy, … mcp_tools=[…14 names…])`.

| Symptom | Cause / fix |
|---|---|
| `/chat` 503 "No LLM configured" | LLM Configuration not attached in this environment, or not redeployed since |
| "Solara Energía system is unreachable", `mcp_tools: []` | Tool Configuration missing, or proxy/Devant error — see `mcp_error` in `/health` |
| MCP 401 from the AMP gateway | header mismatch; set `ENERGY_MCP_API_KEY_HEADER` if you changed the proxy header |
| 504 on a tool call | Devant cold start — disable scale-to-zero on `energymcp`, retry |
| LLM 401/403 | model not allowed in provider Access Control |

### Part G — A2A agent pair (WSO2 Integrator chat agent + Python A2A agent)

The same pack also has a two-agent scenario on Choreo Agent Manager: `solara-customer-assistant` (Chat Agent, WSO2 Integrator,
Project Path `a2a/concierge-agent`) hands the money case to `solara-billing-agent` (A2A Agent, Python, Project Path
`a2a/specialist-agent`), both with `SCENARIO=energy`, on this pack's LLM provider and MCP server (Parts B and C) with
OAuth scopes and roles. Step by step: [`../a2a/runbooks/energy.md`](../a2a/runbooks/energy.md).

## Run locally

```bash
python3.12 -m venv .venv && . .venv/bin/activate
pip install -r requirements.txt
cp .env.example .env   # fill in; then:
set -a; . ./.env; set +a
python main.py
curl -s localhost:8000/chat -H 'content-type: application/json' \
  -d '{"session_id":"t1","message":"Why is my October bill so high? My email is sam@gmail.com"}'
```

Without Devant: `cd iPaaSMocks/energymcp && bal run`, set
`ENERGY_MCP_URL=http://localhost:8084/mcp` (no key) and `OPENAI_API_KEY`.
Verified this way on 2026-11-23: 14 tools discovered; estimated-bill explanation,
meter reading (≈ €42.05 overcharge) and refund request all work.
