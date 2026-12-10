"""Agent, LLM and tool spans for the specialist, so its Agent Manager trace shows the work, not just the A2A request.

Why: Agent Manager's auto instrumentation (an older Traceloop/OpenTelemetry build put on the path at start-up)
doesn't hook LangChain 1.x / LangGraph or this OpenAI SDK version, so a hand-off trace only had the a2a-sdk's
JsonRpcDispatcher spans (2026-12-10). This module records, under the current span:

  invoke_agent <name>      one per hand-off (task id, conversation id, request, answer)
    chat <model>           one per LLM call (model, token usage, prompt and completion)
    execute_tool <tool>    one per MCP tool call (arguments and result)

Attributes follow both the OpenTelemetry GenAI conventions (gen_ai.*) and Traceloop's (traceloop.*,
gen_ai.prompt.N / gen_ai.completion.N), which Agent Manager's trace view reads for Python agents.

Only the OpenTelemetry *API* is used, and it is imported if present: Agent Manager injects it; it is NOT in
requirements.txt (a second copy would clash with the injected one). Without it every call here is a no-op.
"""

from __future__ import annotations

import json
import logging
from contextlib import contextmanager
from typing import Any, Iterator
from uuid import UUID

from langchain_core.callbacks import BaseCallbackHandler

log = logging.getLogger("specialist-agent")

try:
    from opentelemetry import context as otel_context
    from opentelemetry import trace
    from opentelemetry.trace import Status, StatusCode

    _tracer = trace.get_tracer("nordvik.specialist-agent")
except ImportError:  # no OpenTelemetry on the path (local run without it)
    trace = None  # type: ignore[assignment]
    _tracer = None

MAX_ATTR = 8000  # keep span attributes bounded (prompts carry the whole conversation)


def _text(value: Any) -> str:
    s = value if isinstance(value, str) else json.dumps(value, default=str, ensure_ascii=False)
    return s if len(s) <= MAX_ATTR else s[:MAX_ATTR] + "…"


@contextmanager
def agent_span(agent_name: str, task_id: str, context_id: str, request: str) -> Iterator[Any]:
    """The hand-off's root span; LLM and tool spans from SpanCallback nest under it."""
    if _tracer is None:
        yield None
        return
    with _tracer.start_as_current_span(f"invoke_agent {agent_name}") as span:
        span.set_attributes({
            "gen_ai.operation.name": "invoke_agent",
            "gen_ai.agent.name": agent_name,
            "gen_ai.conversation.id": context_id or "",
            "a2a.task.id": task_id or "",
            "traceloop.span.kind": "agent",
            "traceloop.entity.name": agent_name,
            "traceloop.entity.input": _text({"request": request}),
        })
        yield span


def set_agent_output(span: Any, answer: str) -> None:
    if span is not None:
        span.set_attribute("traceloop.entity.output", _text({"answer": answer}))


class SpanCallback(BaseCallbackHandler):
    """LangChain callback: one span per chat-model call and per tool call, parented to the span that was current
    when the agent run started (the agent span), whatever task LangGraph runs the step in."""

    run_inline = True  # called in order on the event loop, not from a thread pool

    def __init__(self) -> None:
        self._spans: dict[UUID, Any] = {}
        self._parent = otel_context.get_current() if _tracer is not None else None

    def _start(self, run_id: UUID, name: str, attrs: dict[str, Any]) -> None:
        if _tracer is None:
            return
        try:
            span = _tracer.start_span(name, context=self._parent, attributes=attrs)
            self._spans[run_id] = span
        except Exception:  # noqa: BLE001 - tracing must never break the agent
            log.debug("span start failed", exc_info=True)

    def _end(self, run_id: UUID, attrs: dict[str, Any] | None = None, error: BaseException | None = None) -> None:
        span = self._spans.pop(run_id, None)
        if span is None:
            return
        try:
            if attrs:
                span.set_attributes(attrs)
            if error is not None:
                span.record_exception(error)
                span.set_status(Status(StatusCode.ERROR, str(error)[:200]))
            span.end()
        except Exception:  # noqa: BLE001
            log.debug("span end failed", exc_info=True)

    # LLM calls
    def on_chat_model_start(self, serialized: dict[str, Any], messages: list[list[Any]], *, run_id: UUID,
                            **kwargs: Any) -> None:
        params = kwargs.get("invocation_params") or {}
        model = params.get("model") or params.get("model_name") or "llm"
        attrs: dict[str, Any] = {
            "gen_ai.operation.name": "chat",
            "gen_ai.system": "openai",
            "gen_ai.request.model": model,
            "llm.request.type": "chat",
            "traceloop.span.kind": "llm",
        }
        flat = messages[0] if messages else []
        for i, m in enumerate(flat):
            attrs[f"gen_ai.prompt.{i}.role"] = {"human": "user", "ai": "assistant"}.get(m.type, m.type)
            attrs[f"gen_ai.prompt.{i}.content"] = _text(m.content or getattr(m, "tool_calls", "") or "")
        tools = params.get("tools") or []
        for i, t in enumerate(tools):
            fn = t.get("function", {}) if isinstance(t, dict) else {}
            if fn.get("name"):
                attrs[f"llm.request.functions.{i}.name"] = fn["name"]
        self._start(run_id, f"chat {model}", attrs)

    def on_llm_end(self, response: Any, *, run_id: UUID, **kwargs: Any) -> None:
        attrs: dict[str, Any] = {}
        try:
            msg = response.generations[0][0].message
            usage = getattr(msg, "usage_metadata", None) or {}
            if usage:
                attrs["gen_ai.usage.input_tokens"] = usage.get("input_tokens", 0)
                attrs["gen_ai.usage.output_tokens"] = usage.get("output_tokens", 0)
                attrs["gen_ai.usage.prompt_tokens"] = usage.get("input_tokens", 0)
                attrs["gen_ai.usage.completion_tokens"] = usage.get("output_tokens", 0)
                attrs["llm.usage.total_tokens"] = usage.get("total_tokens", 0)
            meta = getattr(msg, "response_metadata", None) or {}
            if meta.get("model_name"):
                attrs["gen_ai.response.model"] = meta["model_name"]
            if meta.get("finish_reason"):
                attrs["gen_ai.response.finish_reasons"] = [meta["finish_reason"]]
            attrs["gen_ai.completion.0.role"] = "assistant"
            calls = getattr(msg, "tool_calls", None) or []
            attrs["gen_ai.completion.0.content"] = _text(msg.content or "")
            for i, c in enumerate(calls):
                attrs[f"gen_ai.completion.0.tool_calls.{i}.name"] = c.get("name", "")
                attrs[f"gen_ai.completion.0.tool_calls.{i}.arguments"] = _text(c.get("args", {}))
        except Exception:  # noqa: BLE001
            log.debug("llm span attributes failed", exc_info=True)
        self._end(run_id, attrs)

    def on_llm_error(self, error: BaseException, *, run_id: UUID, **kwargs: Any) -> None:
        self._end(run_id, error=error)

    # MCP tool calls
    def on_tool_start(self, serialized: dict[str, Any], input_str: str, *, run_id: UUID, **kwargs: Any) -> None:
        name = (serialized or {}).get("name") or kwargs.get("name") or "tool"
        inputs = kwargs.get("inputs")
        self._start(run_id, f"execute_tool {name}", {
            "gen_ai.operation.name": "execute_tool",
            "gen_ai.tool.name": name,
            "traceloop.span.kind": "tool",
            "traceloop.entity.name": name,
            "traceloop.entity.input": _text(inputs if inputs is not None else input_str),
        })

    def on_tool_end(self, output: Any, *, run_id: UUID, **kwargs: Any) -> None:
        out = getattr(output, "content", output)
        self._end(run_id, {"traceloop.entity.output": _text(out)})

    def on_tool_error(self, error: BaseException, *, run_id: UUID, **kwargs: Any) -> None:
        self._end(run_id, error=error)
