"""LangGraph ReAct agent: LLM via the Agent Manager LLM proxy, tools via the
Agent Manager MCP proxy (upstream: Solara Energía MCP server on WSO2 Devant)."""

from __future__ import annotations

import logging
from typing import Any

from langchain_openai import ChatOpenAI
from langgraph.checkpoint.memory import InMemorySaver
from langgraph.prebuilt import ToolNode, create_react_agent

from config import Config

log = logging.getLogger("energy-agent")

SYSTEM_PROMPT = (
    "You are the Solara Energía assistant (a fictional Spanish home electricity and gas "
    "supplier). You help customers and Solara staff with accounts, supply points (CUPS), "
    "bills, meter readings, tariffs, refunds, outages and solar/EV partner orders.\n\n"
    "Your tools come from the Solara Energía MCP server (Model Context Protocol), reached "
    "through WSO2 Agent Manager. If asked whether you have MCP access, answer from the tools "
    "you actually have: list them if any are available, otherwise say the MCP server is "
    "currently unreachable.\n"
    "Use the tools for every factual answer — never invent CUPS codes, bill numbers, amounts, "
    "readings, tariffs or refund statuses. Customers are identified by their email address "
    "(the tools call it 'username'); ask for it if you do not have it.\n"
    "Bills: when a bill is marked estimated and the customer gives a real meter reading, "
    "submit it with submitMeterReading (kWh for electricity, m3 for gas) — the result says "
    "whether the estimate overcharged them and by how much; then offer a refund for exactly "
    "that amount. Refunds up to EUR 50 are approved automatically, larger ones go to a human "
    "billing reviewer.\n"
    "Before submitting a reading, changing a tariff or requesting a refund, confirm the "
    "details with the user. Only change a contract or refund status (staff tools) when the "
    "user explicitly asks for it, and state the exact change you made. Amounts are in euros.\n"
    "If no tools are available, say the Solara Energía system is unreachable rather than "
    "guessing."
)


async def load_mcp_tools(cfg: Config) -> list[Any]:
    """Discover tools from the MCP proxy. The agent only holds proxy-level
    credentials (an API key, or an AgentID token); any upstream credential is
    added by the gateway."""
    if not cfg.mcp_url:
        log.warning("No MCP URL injected; starting without MCP tools")
        return []

    from langchain_mcp_adapters.client import MultiServerMCPClient

    if cfg.mcp_auth == "oauth" and not cfg.agentid_ready:
        # AgentID provisioning can land after the first deploy; tool
        # discovery is retried on the next /chat.
        log.warning("MCP_AUTH=oauth but AMP_AGENTID_* not injected yet; no MCP tools")
        return []

    servers: dict[str, dict[str, Any]] = {}
    for i, url in enumerate(cfg.mcp_urls):
        connection: dict[str, Any] = {"url": url, "transport": "streamable_http"}
        if cfg.mcp_auth == "apikey":
            # Header = the MCP server's Security > API Key header (default X-API-Key).
            connection["headers"] = {cfg.mcp_api_key_header: cfg.mcp_api_key}
        elif cfg.mcp_auth == "oauth":
            from agent_identity import AgentIdentityAuth

            # One auth per URL: each token is minted with that URL as resource.
            connection["auth"] = AgentIdentityAuth(cfg, resource=url)
        servers["energy" if i == 0 else f"energy_{i}"] = connection
    client = MultiServerMCPClient(servers)
    return list(await client.get_tools())


def build_llm(cfg: Config) -> ChatOpenAI:
    if cfg.use_llm_provider:
        # The AMP LLM proxy authenticates with the "API-Key" header; blank out
        # Authorization so the SDK's dummy bearer token is never forwarded.
        return ChatOpenAI(
            model=cfg.model,
            temperature=0,
            base_url=cfg.llm_provider_url,
            api_key="not-used",
            default_headers={"API-Key": cfg.llm_provider_key, "Authorization": ""},
        )
    return ChatOpenAI(model=cfg.model, temperature=0, api_key=cfg.openai_api_key)


def root_cause(exc: BaseException) -> str:
    """MCP client errors arrive wrapped in anyio ExceptionGroups ("unhandled
    errors in a TaskGroup"); surface the innermost one, e.g. the gateway's
    HTTP 401/403 for a tool the agent's AgentID scopes don't cover."""
    while isinstance(exc, BaseExceptionGroup) and exc.exceptions:
        exc = exc.exceptions[0]
    return f"{type(exc).__name__}: {exc}"


def _tool_error(exc: Exception) -> str:
    # Returned to the model as the tool result, so a failed MCP call (e.g. a
    # 403 from the gateway) never aborts the turn or leaves an AIMessage with
    # an unanswered tool_call in the session history.
    reason = root_cause(exc)
    log.warning("tool call failed: %s", reason)
    return f"Tool call failed: {reason}. Tell the user this action could not be completed and why."


def build_agent(cfg: Config, tools: list[Any]) -> Any:
    # Conversation memory keyed on the chat session_id (thread_id).
    return create_react_agent(
        model=build_llm(cfg),
        tools=ToolNode(tools, handle_tool_errors=_tool_error) if tools else [],
        prompt=SYSTEM_PROMPT,
        checkpointer=InMemorySaver(),
    )
