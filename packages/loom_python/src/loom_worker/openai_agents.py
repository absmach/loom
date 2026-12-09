# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""OpenAI Agents SDK adapter: journal model calls, tool calls and MCP tool calls.

Inside a Loom worker handler, an agent run built with the OpenAI Agents SDK
(``pip install openai-agents``) becomes durable: each model response, function tool
result and MCP tool result is one journaled step. When a worker is lost or the step
resumes after a wait, the next attempt runs the agent again and gets the recorded
results back instead of repeating (and paying for) them, so it continues where the
lost attempt stopped::

    from agents import Agent, RunConfig, Runner
    from loom_worker.openai_agents import JournaledModelProvider, journaled_tools

    def handle(ctx):
        agent = Agent(name="support", instructions="...", model="gpt-5",
                      tools=journaled_tools(ctx, [lookup_order, refund], effects={"lookup_order": "read_only"}))
        result = Runner.run_sync(agent, ctx.workflow_input["question"],
                                 run_config=RunConfig(model_provider=JournaledModelProvider(ctx)))
        return {"answer": result.final_output}

Model calls are keyed ``model/<n>`` in call order, so run agents that call models
concurrently (``asyncio.gather``) with distinct prefixes or a ``key`` function. Tool
calls are keyed by the call ID in the recorded model response, so parallel tool calls
are safe. A recorded value is at most 64 KiB of JSON.

To stay under a provider's request or token limits across every run, give the
models shared rate limits (``rate_limits=[RateLimit("openai-tpm", units=estimate_tokens,
settle="tokens")]``, also through ``JournaledModelProvider``): each call takes its
units first and settles the response's total tokens afterwards. Grants are journaled
with the call, so a replay takes none.

The model call's journal input is a digest of what shapes it (model, instructions,
input items, tools, output schema), so changed code that asks something different
fails with ``journal_divergence`` instead of reusing an unrelated answer.
"""

from __future__ import annotations

import asyncio
import copy
import dataclasses
import hashlib
import json
import math
import weakref
from typing import Any, AsyncIterator, Callable, Dict, List, Optional, Sequence, Union

from agents.items import ModelResponse
from agents.mcp import MCPServer
from agents.models.interface import Model, ModelProvider
from agents.tool import FunctionTool
from agents.usage import deserialize_usage, serialize_usage
from openai.types.responses import (
    Response,
    ResponseCompletedEvent,
    ResponseOutputItem,
    ResponseOutputItemDoneEvent,
    ResponseUsage,
)
from pydantic import BaseModel, TypeAdapter

from .context import Context, EffectUncertain

__all__ = ["JournaledModel", "JournaledModelProvider", "JournaledMCPServer", "RateLimit", "estimate_tokens",
           "journaled_tools", "rejected_tool_result", "total_tokens", "TOOL_APPROVAL_SCHEMA"]

_OUTPUT = TypeAdapter(List[ResponseOutputItem])
_COUNTERS: "weakref.WeakKeyDictionary[Context, Dict[str, int]]" = weakref.WeakKeyDictionary()
_CALL_ID = "loom.tool_call_id"


def _next(ctx: Context, prefix: str) -> int:
    counters = _COUNTERS.setdefault(ctx, {})
    n = counters.get(prefix, 0)
    counters[prefix] = n + 1
    return n


def _jsonable(value: Any) -> Any:
    if isinstance(value, BaseModel):
        return value.model_dump(mode="json", exclude_none=True)
    if dataclasses.is_dataclass(value) and not isinstance(value, type):
        return {f.name: _jsonable(getattr(value, f.name)) for f in dataclasses.fields(value)}
    if isinstance(value, dict):
        return {str(k): _jsonable(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [_jsonable(v) for v in value]
    if value is None or isinstance(value, (str, int, float, bool)):
        return value
    return repr(type(value).__name__)


@dataclasses.dataclass
class RateLimit:
    """A shared rate limit a model call takes units from first (see ``Context.rate_limit``).

    ``units`` is a number or a function of the call (``{"instructions", "input",
    "max_tokens"}``), such as ``estimate_tokens``; ``limit_key`` selects the limiter's
    bucket (a string or a function of the call). ``settle="tokens"`` corrects the take
    by the response's total tokens; a function of the usage dict returns other units.
    """

    limiter: str
    units: Union[int, Callable[[Dict[str, Any]], int]] = 1
    limit_key: Union[None, str, Callable[[Dict[str, Any]], Optional[str]]] = None
    wait_ms: int = 10_000
    settle: Union[None, str, Callable[[Dict[str, Any]], Optional[int]]] = None


def estimate_tokens(call: Dict[str, Any], default_output: int = 1024) -> int:
    """About four characters per prompt token, plus the call's ``max_tokens`` (or
    ``default_output``): a conservative take to settle with ``settle="tokens"``."""
    prompt = json.dumps([call.get("instructions"), call.get("input")], default=repr)
    return math.ceil(len(prompt) / 4) + (call.get("max_tokens") or default_output)


def total_tokens(usage: Optional[Dict[str, Any]]) -> Optional[int]:
    """Total tokens of a recorded usage (``total_tokens``, else input plus output)."""
    if not usage:
        return None
    if isinstance(usage.get("total_tokens"), int) and usage["total_tokens"] > 0:
        return usage["total_tokens"]
    parts = [usage.get(k) for k in ("input_tokens", "output_tokens") if isinstance(usage.get(k), int)]
    return sum(parts) if parts else None


class JournaledModel(Model):
    """A model whose responses are journaled steps (streamed or not).

    ``effect`` is the journal effect of a model call (default ``billable``: a call a
    lost worker left open runs again within the operation's recovery policy).
    ``prefix`` names the keys (``<prefix>/<n>``); ``key(n)`` names them yourself.
    ``rate_limits`` are shared limits (``RateLimit``) every call takes units from first.
    ``cache_ttl_ms`` reuses a response another run in the same scope recorded for the
    same model, instructions, input and tools within that time (see ``Context.step``).
    ``circuit_breaker`` names the instance's circuit breaker guarding the provider:
    while it is open calls wait or pause the step (see ``Context.step``).
    """

    def __init__(self, ctx: Context, model: Model, *, effect: str = "billable", prefix: str = "model",
                 key: Optional[Callable[[int], str]] = None, rate_limits: Sequence[RateLimit] = (),
                 cache_ttl_ms: Optional[int] = None, circuit_breaker: Optional[str] = None):
        self.ctx = ctx
        self.model = model
        self.effect = effect
        self.prefix = prefix
        self.key = key
        self.rate_limits = list(rate_limits)
        self.cache = {"ttl_ms": cache_ttl_ms} if cache_ttl_ms else None
        self.circuit_breaker = circuit_breaker

    async def _acquire(self, key: str, call: Dict[str, Any]) -> None:
        # In a thread, like step_async; a long wait raises Yield and pauses the step.
        for limit in self.rate_limits:
            units = limit.units(call) if callable(limit.units) else limit.units
            limit_key = limit.limit_key(call) if callable(limit.limit_key) else limit.limit_key
            await asyncio.to_thread(self.ctx.rate_limit, f"{key}/rate/{limit.limiter}", limit.limiter,
                                    max(1, math.ceil(units)), limit_key, limit.wait_ms)

    async def _settle(self, key: str, usage: Optional[Dict[str, Any]]) -> None:
        for limit in self.rate_limits:
            if limit.settle is None:
                continue
            used = total_tokens(usage) if limit.settle == "tokens" else limit.settle(usage or {})
            if isinstance(used, (int, float)):
                await asyncio.to_thread(self.ctx.settle_rate_limit, f"{key}/rate/{limit.limiter}",
                                        max(0, round(used)))

    @staticmethod
    def _call(system_instructions, input, model_settings) -> Dict[str, Any]:
        return {"instructions": system_instructions, "input": _jsonable(input),
                "max_tokens": getattr(model_settings, "max_tokens", None)}

    def get_default_model_settings(self):
        return self.model.get_default_model_settings()

    async def close(self) -> None:
        await self.model.close()

    def _key(self) -> str:
        n = _next(self.ctx, self.prefix)
        return self.key(n) if self.key else f"{self.prefix}/{n}"

    def _input(self, system_instructions, input, tools, output_schema, handoffs, kwargs) -> Dict[str, Any]:
        name = getattr(self.model, "model", None)
        shaping = {
            "model": name if isinstance(name, str) else type(self.model).__name__,
            "instructions": system_instructions,
            "input": _jsonable(input),
            "tools": sorted(getattr(t, "name", type(t).__name__) for t in tools),
            "handoffs": sorted(getattr(h, "tool_name", "") for h in handoffs),
            "output_schema": output_schema.json_schema() if output_schema and not output_schema.is_plain_text() else None,
            "previous_response_id": kwargs.get("previous_response_id"),
            "conversation_id": kwargs.get("conversation_id"),
        }
        canonical = json.dumps(shaping, sort_keys=True, separators=(",", ":"), default=repr)
        return {"model": shaping["model"], "params_sha256": hashlib.sha256(canonical.encode()).hexdigest()}

    async def get_response(self, system_instructions, input, model_settings, tools, output_schema, handoffs,
                           tracing, **kwargs) -> ModelResponse:
        key = self._key()
        await self._acquire(key, self._call(system_instructions, input, model_settings))

        async def call():
            response = await self.model.get_response(system_instructions, input, model_settings, tools,
                                                     output_schema, handoffs, tracing, **kwargs)
            return {"output": [_jsonable(item) for item in response.output],
                    "usage": serialize_usage(response.usage),
                    "response_id": response.response_id, "request_id": response.request_id}

        recorded = await self.ctx.step_async(
            key, self.effect, call, input=self._input(system_instructions, input, tools, output_schema, handoffs, kwargs),
            cache=self.cache, circuit_breaker=self.circuit_breaker)
        await self._settle(key, recorded["usage"])
        return ModelResponse(output=_OUTPUT.validate_python(recorded["output"]),
                             usage=deserialize_usage(recorded["usage"]),
                             response_id=recorded.get("response_id"), request_id=recorded.get("request_id"))

    async def stream_response(self, system_instructions, input, model_settings, tools, output_schema, handoffs,
                              tracing, **kwargs) -> AsyncIterator[Any]:
        """Stream live on the first attempt and record the completed response; a later
        attempt yields only the recorded ``response.completed`` event."""
        key = self._key()
        await self._acquire(key, self._call(system_instructions, input, model_settings))
        events: asyncio.Queue = asyncio.Queue()
        live = []

        async def call():
            live.append(True)
            done, items = None, []
            async for event in self.model.stream_response(system_instructions, input, model_settings, tools,
                                                          output_schema, handoffs, tracing, **kwargs):
                await events.put(event)
                if isinstance(event, ResponseOutputItemDoneEvent):
                    items.append(event.item)
                if isinstance(event, ResponseCompletedEvent):
                    done = event.response
            if done is None:
                raise RuntimeError("model stream ended without response.completed")
            return {"response": {"id": done.id, "created_at": done.created_at, "model": done.model,
                                 "output": [_jsonable(item) for item in (done.output or items)],
                                 "usage": _jsonable(done.usage) if done.usage else None}}

        task = asyncio.ensure_future(self.ctx.step_async(
            key, self.effect, call, input=self._input(system_instructions, input, tools, output_schema, handoffs, kwargs),
            cache=self.cache, circuit_breaker=self.circuit_breaker))
        try:
            while not task.done() or not events.empty():
                getter = asyncio.ensure_future(events.get())
                await asyncio.wait({getter, task}, return_when=asyncio.FIRST_COMPLETED)
                if getter.done():
                    yield getter.result()
                else:
                    getter.cancel()
            recorded = task.result()
        finally:
            if not task.done():
                task.cancel()
        await self._settle(key, recorded["response"].get("usage"))
        if not live:
            r = recorded["response"]
            response = Response.model_construct(
                id=r["id"], created_at=r["created_at"], model=r["model"], object="response", status="completed",
                output=_OUTPUT.validate_python(r["output"]), parallel_tool_calls=False, tool_choice="auto",
                tools=[], usage=ResponseUsage.model_validate(r["usage"]) if r.get("usage") else None)
            yield ResponseCompletedEvent.model_construct(type="response.completed", response=response,
                                                         sequence_number=0)


class JournaledModelProvider(ModelProvider):
    """Journal every model an agent run resolves by name, including handoff targets:
    ``RunConfig(model_provider=JournaledModelProvider(ctx))``. ``provider`` defaults to
    the SDK's ``MultiProvider``; other keyword options go to ``JournaledModel``. An agent
    given a model object rather than a name needs ``JournaledModel(ctx, model)``."""

    def __init__(self, ctx: Context, provider: Optional[ModelProvider] = None, **options: Any):
        if provider is None:
            from agents.models.multi_provider import MultiProvider
            provider = MultiProvider()
        self.ctx = ctx
        self.provider = provider
        self.options = options

    def get_model(self, model_name: Optional[str]) -> Model:
        return JournaledModel(self.ctx, self.provider.get_model(model_name), **self.options)

    async def aclose(self) -> None:
        close = getattr(self.provider, "aclose", None)
        if close is not None:
            await close()


def _output(value: Any) -> Any:
    try:
        json.dumps(value)
        return value
    except (TypeError, ValueError):
        return _jsonable(value) if isinstance(value, (BaseModel, list, tuple, dict)) else str(value)


UNCERTAIN_MESSAGE = ("This tool call was interrupted and may or may not have taken effect. It was not "
                     "repeated. Check whether it happened before calling the tool again.")


def uncertain_tool_result(error: EffectUncertain) -> str:
    """What a tool call that may or may not have taken effect returns to the model by
    default, so the agent decides (check, ask, or call again) instead of the run
    stopping or the call repeating."""
    return json.dumps({"loom_outcome": "unknown", "message": UNCERTAIN_MESSAGE,
                       "idempotency_key": error.idempotency_key})


TOOL_APPROVAL_SCHEMA = {
    "type": "object",
    "required": ["approved"],
    "properties": {"approved": {"type": "boolean"}, "input": {"type": "object"}, "reason": {"type": "string"}},
}


def rejected_tool_result(answer: Dict[str, Any]) -> str:
    """What a tool call a person declined (or did not answer in time) returns to the
    model by default, so the agent can go on without it."""
    result = {"loom_outcome": "rejected", "message": "A person declined this tool call. It was not run."}
    if isinstance(answer.get("reason"), str):
        result["reason"] = answer["reason"]
    return json.dumps(result)


def journaled_tools(ctx: Context, tools: List[Any], *, effect: str = "uncertain_mutation",
                    effects: Optional[Dict[str, str]] = None,
                    reconcile: Optional[Dict[str, Callable[[str, Optional[str]], Optional[Dict[str, Any]]]]] = None,
                    on_uncertain: Callable[[EffectUncertain, str, str], Any] = lambda e, name, args: uncertain_tool_result(e),
                    approval: Optional[Dict[str, Union[bool, Callable[[Any], bool]]]] = None,
                    approval_timeout_ms: int = 604_800_000,
                    on_rejected: Callable[[Dict[str, Any], str, str], Any] = lambda answer, name, args: rejected_tool_result(answer),
                    ) -> List[Any]:
    """Journal each function tool's call under ``tool/<name>/<call_id>``.

    ``effect`` is the default effect (``uncertain_mutation``: a call a lost worker left
    open is never repeated on its own); ``effects`` sets it per tool, such as
    ``{"search": "read_only"}``. ``reconcile[name](arguments_json, idempotency_key)``
    returns ``{"completed": result}``, ``{"failed": result}``, ``{"not_started": True}``
    or None. A call nothing could settle returns ``on_uncertain(error, name,
    arguments)`` to the model (default ``uncertain_tool_result``: it may have
    happened); raise from it to fail the step instead. Hosted tools (web search, code interpreter) run
    inside the model call and are recorded with its response; other tools are
    returned unchanged. A result that is not JSON is recorded as its text.

    ``approval`` asks a person before a tool runs: ``{"refund": True}`` or
    ``{"send_email": lambda args: not args["to"].endswith("@example.com")}`` (decide
    from the parsed arguments alone). The step asks (``ctx.ask``, key
    ``tool/<name>/<call_id>/approval``) with ``{"tool", "input", "tool_call_id"}`` and
    pauses without holding the worker; the answer (``{"approved", "input"?, "reason"?}``)
    is recorded, so the tool runs once with the approved (or edited) arguments, or
    never. No answer within ``approval_timeout_ms`` counts as declined. A declined call
    returns ``on_rejected(answer, name, arguments)`` to the model (default
    ``rejected_tool_result``); raise from it to fail the step instead. The SDK's own
    ``needs_approval`` is turned off for these tools: Loom asks instead.
    """
    effects, reconcile, approval = effects or {}, reconcile or {}, approval or {}
    wrapped = []
    for tool in tools:
        if not isinstance(tool, FunctionTool):
            wrapped.append(tool)
            continue
        original, name = tool.on_invoke_tool, tool.name
        check = reconcile.get(name)

        rule = approval.get(name)

        def invoke(tool_ctx, arguments, _original=original, _name=name, _check=check, _rule=rule):
            async def journaled_call():
                args = arguments
                if _rule:
                    try:
                        parsed = json.loads(arguments) if arguments else {}
                    except ValueError:
                        parsed = arguments
                    if _rule is True or _rule(parsed):
                        answered, answer = await asyncio.to_thread(
                            ctx.ask, f"tool/{_name}/{tool_ctx.tool_call_id}/approval",
                            {"tool": _name, "input": parsed, "tool_call_id": tool_ctx.tool_call_id},
                            TOOL_APPROVAL_SCHEMA, approval_timeout_ms)
                        if not answered:
                            return on_rejected({"approved": False, "reason": "no answer in time"}, _name, arguments)
                        if not answer.get("approved"):
                            return on_rejected(answer, _name, arguments)
                        if answer.get("input") is not None:
                            args = json.dumps(answer["input"])

                async def run():
                    return _output(await _original(tool_ctx, args))

                settle = (lambda k: _check(args, k)) if _check else None
                try:
                    return await ctx.step_async(f"tool/{_name}/{tool_ctx.tool_call_id}", effects.get(_name, effect),
                                                run, input={"tool": _name, "arguments": args}, reconcile=settle)
                except EffectUncertain as error:
                    return on_uncertain(error, _name, args)

            return journaled_call()

        journaled = copy.copy(tool)
        journaled.on_invoke_tool = invoke
        if rule and hasattr(journaled, "needs_approval"):
            journaled.needs_approval = False
        wrapped.append(journaled)
    return wrapped


class JournaledMCPServer(MCPServer):
    """An MCP server whose tool calls are journaled under ``mcp/<server>/<call_id>``:
    ``Agent(mcp_servers=[JournaledMCPServer(ctx, server)])``. Connect and clean up the
    wrapped server as usual. ``effect`` and ``effects`` (per tool name) are the journal
    effects, default ``uncertain_mutation``; MCP tool annotations are hints only, so
    mark read-only tools yourself. Listing tools and prompts is not journaled.

    ``approval`` asks a person before tools run, as for ``journaled_tools``:
    ``{"delete_file": True}`` or a test on the parsed arguments. The step asks under
    ``mcp/<server>/<call_id>/approval`` with ``{"server", "tool", "input",
    "tool_call_id"}``; the tool then runs once with the approved (or edited) arguments,
    or the model gets ``on_rejected(answer, tool, arguments)`` as the tool's error
    result. The server's own ``require_approval`` is turned off for those tools."""

    def __init__(self, ctx: Context, server: MCPServer, *, effect: str = "uncertain_mutation",
                 effects: Optional[Dict[str, str]] = None,
                 approval: Optional[Dict[str, Union[bool, Callable[[Any], bool]]]] = None,
                 approval_timeout_ms: int = 604_800_000,
                 on_rejected: Callable[[Dict[str, Any], str, Any], Any] = lambda answer, tool, args: rejected_tool_result(answer)):
        # Not calling MCPServer.__init__: every other attribute reads through to the
        # wrapped server, so its guardrail and output settings (and approval for the
        # tools Loom does not approve) apply.
        self._loom_ctx = ctx
        self._loom_server = server
        self._loom_effect = effect
        self._loom_effects = effects or {}
        self._loom_approval = approval or {}
        self._loom_approval_timeout_ms = approval_timeout_ms
        self._loom_on_rejected = on_rejected

    def _get_needs_approval_for_tool(self, tool, agent):
        # Loom asks for these itself; the SDK's approval would interrupt the run.
        if self._loom_approval.get(getattr(tool, "name", None)):
            return False
        return self._loom_server._get_needs_approval_for_tool(tool, agent)

    def __getattr__(self, name: str) -> Any:
        if name.startswith("_loom_"):
            raise AttributeError(name)
        return getattr(self._loom_server, name)

    @property
    def name(self) -> str:
        return self._loom_server.name

    @property
    def cached_tools(self):
        return self._loom_server.cached_tools

    @property
    def tool_meta_resolver(self):
        # The SDK resolves request metadata with the tool call's context: carry the
        # call ID (from the recorded model response) to call_tool, then strip it.
        inner = getattr(self._loom_server, "tool_meta_resolver", None)

        async def resolve(meta_ctx):
            meta = inner(meta_ctx) if inner else None
            if asyncio.iscoroutine(meta):
                meta = await meta
            call_id = getattr(meta_ctx.run_context, "tool_call_id", None)
            return {**(meta or {}), _CALL_ID: call_id} if call_id else meta

        return resolve

    async def connect(self):
        return await self._loom_server.connect()

    async def cleanup(self):
        return await self._loom_server.cleanup()

    async def list_tools(self, run_context=None, agent=None):
        return await self._loom_server.list_tools(run_context, agent)

    async def list_prompts(self):
        return await self._loom_server.list_prompts()

    async def get_prompt(self, name, arguments=None):
        return await self._loom_server.get_prompt(name, arguments)

    async def call_tool(self, tool_name, arguments, meta=None):
        from mcp.types import CallToolResult

        meta = dict(meta or {})
        call_id = meta.pop(_CALL_ID, None)

        async def call():
            result = await (self._loom_server.call_tool(tool_name, arguments, meta=meta) if meta
                            else self._loom_server.call_tool(tool_name, arguments))
            return result.model_dump(mode="json", by_alias=True, exclude_none=True)

        if call_id is None:  # Called outside an agent run: nothing stable to key on.
            return CallToolResult.model_validate(await call())
        rule = self._loom_approval.get(tool_name)
        if rule and (rule is True or rule(arguments or {})):
            answered, answer = await asyncio.to_thread(
                self._loom_ctx.ask, f"mcp/{self.name}/{call_id}/approval",
                {"server": self.name, "tool": tool_name, "input": arguments or {}, "tool_call_id": call_id},
                TOOL_APPROVAL_SCHEMA, self._loom_approval_timeout_ms)
            declined = None if answered and answer.get("approved") else (
                answer if answered else {"approved": False, "reason": "no answer in time"})
            if declined is not None:
                result = self._loom_on_rejected(declined, tool_name, arguments)
                return CallToolResult.model_validate(
                    {"isError": True, "content": [{"type": "text", "text": result if isinstance(result, str) else json.dumps(result)}]})
            if answer.get("input") is not None:
                arguments = answer["input"]
        try:
            recorded = await self._loom_ctx.step_async(
                f"mcp/{self.name}/{call_id}", self._loom_effects.get(tool_name, self._loom_effect), call,
                input={"server": self.name, "tool": tool_name, "arguments": arguments})
        except EffectUncertain as error:
            # Tell the model the call may have happened, as for function tools.
            return CallToolResult.model_validate(
                {"isError": True, "content": [{"type": "text", "text": uncertain_tool_result(error)}]})
        return CallToolResult.model_validate(recorded)
