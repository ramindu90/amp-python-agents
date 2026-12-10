"""The specialist's engine: a LangGraph ReAct agent with the scenario's prompt and only the MCP tools
the scenario allows this agent (least privilege), wrapped in an A2A ``AgentExecutor``.

LLM via the Agent Manager LLM proxy (``API-Key`` header) or OpenAI directly for local runs; MCP tools via
the Agent Manager MCP proxy (API key or AgentID token), or straight at the MCP server locally.
"""

from __future__ import annotations

import asyncio
import json
import logging
import pathlib
from typing import Any

from a2a.helpers import new_task_from_user_message, new_text_part
from a2a.server.agent_execution import AgentExecutor, RequestContext
from a2a.server.events import EventQueue
from a2a.server.tasks import TaskUpdater
from langchain_core.messages import AIMessage, HumanMessage
from langchain_openai import ChatOpenAI
from langgraph.checkpoint.memory import InMemorySaver
from langgraph.prebuilt import ToolNode, create_react_agent

from config import Config
from tracing import SpanCallback, agent_span, set_agent_output

log = logging.getLogger("specialist-agent")

CONFIG = Config.from_env()


def load_scenario(scenario_id: str) -> dict[str, Any]:
    path = pathlib.Path(__file__).parent / "scenarios" / f"{scenario_id}.json"
    if not path.exists():
        known = ", ".join(sorted(p.stem for p in path.parent.glob("*.json")))
        raise SystemExit(f"Unknown SCENARIO {scenario_id!r}. Known: {known}")
    return json.loads(path.read_text())


SCENARIO = load_scenario(CONFIG.scenario)
SPEC = SCENARIO["specialist"]


def root_cause(exc: BaseException) -> str:
    while isinstance(exc, BaseExceptionGroup) and exc.exceptions:
        exc = exc.exceptions[0]
    return f"{type(exc).__name__}: {exc}"


async def load_mcp_tools(cfg: Config) -> list[Any]:
    if not cfg.mcp_url:
        log.warning("No MCP URL configured; starting without tools")
        return []
    from langchain_mcp_adapters.client import MultiServerMCPClient

    if cfg.mcp_auth == "oauth" and not cfg.agentid_ready:
        log.warning("MCP_AUTH=oauth but AMP_AGENTID_* not injected yet; no MCP tools")
        return []
    servers: dict[str, dict[str, Any]] = {}
    for i, url in enumerate(cfg.mcp_urls):
        connection: dict[str, Any] = {"url": url, "transport": "streamable_http"}
        if cfg.mcp_auth == "apikey":
            connection["headers"] = {cfg.mcp_api_key_header: cfg.mcp_api_key}
        elif cfg.mcp_auth == "oauth":
            from agent_identity import AgentIdentityAuth

            connection["auth"] = AgentIdentityAuth(cfg, resource=url)
        servers[f"mcp_{i}"] = connection
    tools = list(await MultiServerMCPClient(servers).get_tools())
    allowed = set(SPEC.get("tools") or [])
    kept = [t for t in tools if not allowed or t.name in allowed]
    log.info("MCP tools: offered=%s kept=%s", [t.name for t in tools], [t.name for t in kept])
    return kept


def build_llm(cfg: Config) -> ChatOpenAI:
    if cfg.use_llm_provider:
        return ChatOpenAI(
            model=cfg.model,
            temperature=0,
            base_url=cfg.llm_provider_url,
            api_key="not-used",
            default_headers={"API-Key": cfg.llm_provider_key, "Authorization": ""},
        )
    return ChatOpenAI(model=cfg.model, temperature=0, api_key=cfg.openai_api_key)


def _tool_error(exc: Exception) -> str:
    reason = root_cause(exc)
    log.warning("tool call failed: %s", reason)
    return f"Tool call failed: {reason}. Say this action could not be completed and why."


class Engine:
    """Builds the ReAct agent lazily and retries MCP discovery until tools are found."""

    def __init__(self) -> None:
        self.agent: Any = None
        self.tool_names: list[str] = []
        self.mcp_error = ""
        self._lock = asyncio.Lock()

    async def get(self) -> Any:
        async with self._lock:
            if self.agent is not None and (self.tool_names or not CONFIG.mcp_url):
                return self.agent
            self.mcp_error = ""
            try:
                tools = await load_mcp_tools(CONFIG)
            except Exception as exc:  # noqa: BLE001
                self.mcp_error = root_cause(exc)
                log.exception("MCP tool discovery failed (%s): %s", CONFIG.mcp_url, self.mcp_error)
                tools = []
            self.tool_names = [t.name for t in tools]
            self.agent = create_react_agent(
                model=build_llm(CONFIG),
                tools=ToolNode(tools, handle_tool_errors=_tool_error) if tools else [],
                prompt=SPEC["instructions"],
                checkpointer=InMemorySaver(),
            )
            log.info(
                "specialist ready (scenario=%s, llm=%s, model=%s, mcp_auth=%s, tools=%s)",
                CONFIG.scenario,
                "agent-manager-proxy" if CONFIG.use_llm_provider else "openai-direct",
                CONFIG.model,
                CONFIG.mcp_auth,
                self.tool_names,
            )
            return self.agent


ENGINE = Engine()


class SpecialistExecutor(AgentExecutor):
    """One A2A task per hand-off: run the ReAct agent on the request and return its answer as an artifact.
    The A2A contextId is the conversation thread, so follow-ups in the same context keep their history."""

    async def execute(self, context: RequestContext, event_queue: EventQueue) -> None:
        await event_queue.enqueue_event(new_task_from_user_message(context.message))
        updater = TaskUpdater(event_queue, context.task_id, context.context_id)
        text = context.get_user_input().strip()
        if not text:
            await updater.reject(updater.new_agent_message([new_text_part("Send the request as message text.")]))
            return
        if not CONFIG.llm_configured:
            await updater.failed(
                updater.new_agent_message([new_text_part("No LLM configured for the specialist agent.")])
            )
            return
        await updater.start_work()
        try:
            agent = await ENGINE.get()
            with agent_span(SPEC["name"], context.task_id, context.context_id, text) as span:
                result = await agent.ainvoke(
                    {"messages": [HumanMessage(content=text)]},
                    config={
                        "configurable": {"thread_id": context.context_id or context.task_id},
                        "callbacks": [SpanCallback()],
                    },
                )
                answer = next(
                    (m.content for m in reversed(result["messages"]) if isinstance(m, AIMessage) and m.content),
                    "No answer.",
                )
                set_agent_output(span, str(answer))
            await updater.add_artifact([new_text_part(str(answer))], name="answer.txt", last_chunk=True)
            await updater.complete(updater.new_agent_message([new_text_part("Done.")]))
            log.info("task %s completed", context.task_id)
        except Exception as exc:  # noqa: BLE001
            log.exception("task %s failed", context.task_id)
            await updater.failed(
                updater.new_agent_message([new_text_part(f"The specialist could not finish: {root_cause(exc)}")])
            )

    async def cancel(self, context: RequestContext, event_queue: EventQueue) -> None:
        await TaskUpdater(event_queue, context.task_id, context.context_id).cancel()
