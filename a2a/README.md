# A2A pair on Choreo Agent Manager: WSO2 Integrator chat agent + Python A2A specialist

Two agents that work together through **Choreo Agent Manager** (`console.cloud.choreolabs.com`, formerly WSO2 Agent
Manager Cloud). Every industry pack has this pair; the env var `SCENARIO` picks the pack:

- `concierge-agent/`: the customer-facing **Chat Agent**, built with **WSO2 Integrator (Ballerina 2201.13.4)**. It
  answers from the pack's MCP tools and hands the pack's money case (return, claim, refund) to the specialist over **A2A 1.0**.
- `specialist-agent/`: the **A2A Agent** in Python (official `a2a-sdk`, LangGraph) that owns that case, with its own,
  different tool allowlist.
- `runbooks/<pack>.md`: the console runbook per pack (MCP OAuth scopes, both agents, roles and group, test prompts with
  expected answers, traces, evaluation, governance moves).

| `SCENARIO` | Brand | Concierge (Chat Agent) | Specialist (A2A Agent) | Runbook |
|---|---|---|---|---|
| `retail` | Nordvik Studio | `nordvik-shopping-assistant` | `nordvik-returns-agent` (Process a return) | [runbooks/retail.md](runbooks/retail.md) |
| `insurance` | HealthGuard Insurance | `healthguard-member-assistant` | `healthguard-claims-agent` (File a claim) | [runbooks/insurance.md](runbooks/insurance.md) |
| `energy` | Solara Energía | `solara-customer-assistant` | `solara-billing-agent` (Request a bill refund) | [runbooks/energy.md](runbooks/energy.md) |
| `tax` | Civica Tax Agency | `civica-taxpayer-assistant` | `civica-refund-agent` (Request a tax refund) | [runbooks/tax.md](runbooks/tax.md) |

Agent Manager settings, the same for every pack (the runbook has the names):

| | Specialist | Concierge |
|---|---|---|
| Repository / Branch | `https://github.com/ramindu90/amp-python-agents` / `main` | same |
| Project Path | `a2a/specialist-agent` | `a2a/concierge-agent` |
| Build | Python 3.12, start command `python main.py` | Ballerina (version from `Ballerina.toml`) |
| Agent type | **A2A Agent**, port **9099** | **Chat Agent**, port 8000, `/chat` |
| Environment variables | `SCENARIO=<pack>`, `MCP_AUTH=oauth` | `SCENARIO=<pack>`, `MCP_AUTH=oauth`, `SPECIALIST_A2A_URL=<specialist invoke URL>`, `SPECIALIST_A2A_API_KEY=<its API key>` (secret) |
| LLM / MCP | `<pack>-openai` / `<pack>-mcp` | same |

Deploy the specialist first. With an API-key MCP proxy instead of OAuth, leave `MCP_AUTH` out.

These folders are copies. The source, the scenario files, the local runner (`run-local.sh`, `test.sh`) and the
troubleshooting table are in the WSO2 demo platform repository, `features/agent-manager/integrator-a2a/` (README.md
there); refresh these copies with its `sync-to-amp-python-agents.sh`. The runbooks are generated from the scenario
files; don't edit them here.
