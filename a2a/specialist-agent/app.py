"""A2A 1.0 server for the specialist agent (same layout as Agent Manager's samples/a2a-agent):

  * GET  /.well-known/agent-card.json  - the agent card, built from the scenario file
  * POST /rpc                          - JSON-RPC transport (SendMessage, GetTask, ...)
  * POST /rest/...                     - HTTP+JSON transport (/message:send, /tasks/{id}, ...)
  * GET  /health                       - readiness and configuration summary

Agent Manager publishes an "A2A Agent" with exactly these prefixes and rewrites the card's URLs to the
gateway, so callers always go through the gateway (auth, CORS, traces).
"""

from __future__ import annotations

import logging
import os
from typing import Any, Awaitable, Callable

from dotenv import load_dotenv

load_dotenv()

from a2a.server.request_handlers import DefaultRequestHandler  # noqa: E402
from a2a.server.routes.agent_card_routes import create_agent_card_routes  # noqa: E402
from a2a.server.routes.fastapi_routes import add_a2a_routes_to_fastapi  # noqa: E402
from a2a.server.routes.jsonrpc_routes import create_jsonrpc_routes  # noqa: E402
from a2a.server.routes.rest_routes import create_rest_routes  # noqa: E402
from a2a.server.tasks import InMemoryTaskStore  # noqa: E402
from a2a.types.a2a_pb2 import AgentCapabilities, AgentCard, AgentInterface, AgentSkill  # noqa: E402
from fastapi import FastAPI  # noqa: E402

from agent import CONFIG, ENGINE, SCENARIO, SPEC, SpecialistExecutor  # noqa: E402

logging.basicConfig(level=logging.INFO)

# Not PORT: Agent Manager injects PORT=8080 into every container, while the A2A Agent type routes and
# health-checks the port set on the agent (9099) -> the agent was restarted every 5 minutes.
PORT = int(os.getenv("A2A_PORT", "9099"))
RPC_PATH = "/rpc"
REST_PATH = "/rest"
PROTOCOL_VERSION = "1.0"
VERSION_HEADER = b"a2a-version"


class DefaultProtocolVersion:
    """Stamp A2A-Version: 1.0 on direct (local) calls that omit it; behind the gateway it is mandatory."""

    def __init__(self, app: Callable) -> None:
        self.app = app

    async def __call__(self, scope: dict[str, Any], receive: Callable[[], Awaitable[dict[str, Any]]],
                       send: Callable[[dict[str, Any]], Awaitable[None]]) -> None:
        if scope["type"] == "http" and not any(k.lower() == VERSION_HEADER and v for k, v in scope["headers"]):
            scope = {**scope, "headers": [*scope["headers"], (VERSION_HEADER, b"1.0")]}
        await self.app(scope, receive, send)


def build_agent_card() -> AgentCard:
    base_url = (os.getenv("AGENT_PUBLIC_BASE_URL") or f"http://localhost:{PORT}").rstrip("/")
    skill = SPEC["skill"]
    return AgentCard(
        name=SPEC["name"],
        description=f'{SPEC["description"]} ({SCENARIO["brand"]})',
        version="1.0.0",
        capabilities=AgentCapabilities(streaming=False, push_notifications=False),
        default_input_modes=["text/plain"],
        default_output_modes=["text/plain"],
        supported_interfaces=[
            AgentInterface(url=f"{base_url}{RPC_PATH}", protocol_binding="JSONRPC", protocol_version=PROTOCOL_VERSION),
            AgentInterface(url=f"{base_url}{REST_PATH}", protocol_binding="HTTP+JSON", protocol_version=PROTOCOL_VERSION),
        ],
        skills=[
            AgentSkill(
                id=skill["id"],
                name=skill["name"],
                description=skill["description"],
                tags=skill.get("tags", []),
                examples=skill.get("examples", []),
            )
        ],
    )


card = build_agent_card()
handler = DefaultRequestHandler(agent_executor=SpecialistExecutor(), task_store=InMemoryTaskStore(), agent_card=card)

app = FastAPI(title=SPEC["displayName"])
app.add_middleware(DefaultProtocolVersion)
add_a2a_routes_to_fastapi(
    app,
    agent_card_routes=create_agent_card_routes(card),
    jsonrpc_routes=create_jsonrpc_routes(handler, rpc_url=RPC_PATH),
    rest_routes=create_rest_routes(handler, path_prefix=REST_PATH),
)


@app.get("/health")
def health() -> dict[str, Any]:
    return {
        "status": "ok",
        "scenario": CONFIG.scenario,
        "agent": SPEC["name"],
        "llm": "agent-manager-proxy" if CONFIG.use_llm_provider else ("openai-direct" if CONFIG.openai_api_key else "not-configured"),
        "mcp_url": CONFIG.mcp_url or None,
        "mcp_auth": CONFIG.mcp_auth if CONFIG.mcp_url else None,
        "tools": ENGINE.tool_names,
        "mcp_error": ENGINE.mcp_error or None,
    }
