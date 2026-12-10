# Agent Manager demo agents (Python)

One repository, one folder per industry use case of the WSO2 demo
(`k8-artefacts-apim-bi-elk/use_cases/<id>`). Each folder is a self-contained
platform-hosted **Chat Agent** for Choreo Agent Manager (formerly WSO2 Agent Manager) (LangGraph ReAct agent,
FastAPI `/chat` on port 8000, LLM via an AMP LLM proxy, tools via an AMP MCP proxy
whose upstream is that use case's MCP server on WSO2 Devant —
GitHub [`ramindu90/iPaaSMocks`](https://github.com/ramindu90/iPaaSMocks), folder `<id>mcp`).

| Folder (AMP **Project Path**) | Use case | MCP server on Devant (iPaaSMocks folder) |
|---|---|---|
| `insurance` | HealthGuard Insurance | `insurancemcp` |
| `energy` | Solara Energía | `energymcp` |
| `tax` | Civica Tax Agency | `taxmcp` |
| `retail` | Nordvik Studio | `retailmcp` |
| `a2a/concierge-agent` + `a2a/specialist-agent` | A2A pair, required for every pack (`SCENARIO=<id>`): WSO2 Integrator (Ballerina) chat agent + Python A2A specialist; runbook per pack in `a2a/runbooks/<id>.md` | the pack's `<id>mcp` |

When adding the agent in Agent Manager (**Add Agent → Platform-Hosted Agent → Source Code**):
repository `https://github.com/ramindu90/amp-python-agents`, branch `main`, **Project Path = the
folder** (e.g. `tax`), Python 3.12, start command `python main.py`, agent type Chat Agent.
The step-by-step runbook (Devant deploy, LLM provider, MCP server, agent, test prompts) is
each folder's `README.md`.

Adding a new use case: add its A2A scenario in the platform repo (playbook G.3; the runbook lands in `a2a/runbooks/<id>.md` after a sync) and link it from Part G of the folder README; copy the closest folder to `<id>/`, rename the env prefix
(`<ID>_MCP_*`), rewrite the system prompt in `agent.py` and the README's tool table, demo
data and test prompts; add `<id>mcp` to iPaaSMocks from the k8s pack's `mock_<id>_backend`
(types, logic, data, mcp_server — no REST services).

Same pattern: `retail/` was copied from `tax/` (2026-12-07).

The earlier single-agent repos `amp-insurance-agent` and `amp-energy-agent` are superseded by
the `insurance/` and `energy/` folders here (same code).
