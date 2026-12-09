# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""OpenAI Agents SDK adapter: a second attempt replays model, tool and MCP results
from the journal instead of calling them again. Skipped without openai-agents."""

import asyncio
import json
import os
import sys
import unittest

sys.path.insert(0, os.path.join(os.path.dirname(__file__), "..", "src"))

try:
    import agents  # noqa: F401
except ImportError:  # pragma: no cover
    agents = None

if agents is not None:
    from agents import Agent, RunConfig, Runner, function_tool
    from agents.items import ModelResponse
    from agents.mcp import MCPServer
    from agents.models.interface import Model, ModelProvider
    from agents.usage import Usage
    from mcp.types import CallToolResult, TextContent, Tool
    from openai.types.responses import (
        Response,
        ResponseCompletedEvent,
        ResponseFunctionToolCall,
        ResponseOutputMessage,
        ResponseOutputText,
    )

    from loom_worker.context import Context, Yield
    from loom_worker.openai_agents import (TOOL_APPROVAL_SCHEMA, JournaledMCPServer, JournaledModelProvider,
                                           RateLimit, estimate_tokens, journaled_tools, rejected_tool_result,
                                           total_tokens)

IDENTITY = {"workflow_id": "w", "attempt_id": "a", "claim_id": "c"}


class Divergence(Exception):
    pass


class Journal:
    """The worker protocol's journal, in memory; results round-trip through JSON."""

    def __init__(self):
        self.entries = {}
        self.taken = []
        self.answers = {}
        self.asked = []

    def post(self, path, body):
        key = body["key"]
        # A question is answered from `answers` once; until then the step pauses.
        if body.get("kind") == "ask":
            if key not in self.entries:
                self.asked.append((key, body["question"], body.get("answer_schema")))
                if key not in self.answers:
                    return {"state": "yield"}
                answer = self.answers[key]
                self.entries[key] = {"input": None, "outcome": "completed",
                                     "result": None if answer == "timeout" else answer,
                                     "wait_outcome": "timed_out" if answer == "timeout" else "signalled"}
            entry = self.entries[key]
            return {"state": "completed", "result": entry["result"], "wait_outcome": entry["wait_outcome"]}
        # Rate-limit grants and settlements are entries recorded once.
        if body.get("kind") in ("rate_limit", "rate_limit_settle"):
            if key not in self.entries:
                if body["kind"] == "rate_limit":
                    result = {"units": body["units"], "remaining": 100}
                else:
                    result = {"delta": body["units"] - self.entries[body["acquired_key"]]["result"]["units"]}
                self.taken.append((key, body["units"]))
                self.entries[key] = {"input": None, "outcome": "completed", "result": result}
            return {"state": "completed", "result": self.entries[key]["result"]}
        if path.endswith("journal_begin"):
            entry = self.entries.get(key)
            if entry is not None:
                if entry["input"] != body.get("input"):
                    raise Divergence(key)
                return {"state": entry["outcome"], "result": entry["result"]}
            self.entries[key] = {"input": body.get("input"), "outcome": "open", "result": None}
            return {"state": "new", "idempotency_key": "loom_" + key}
        self.entries[key].update(outcome=body["outcome"], result=json.loads(json.dumps(body["result"])))
        return {}


def call(name, arguments, call_id):
    return ResponseFunctionToolCall(type="function_call", id="fc_" + call_id, call_id=call_id, name=name,
                                    arguments=json.dumps(arguments), status="completed")


def say(text):
    return ResponseOutputMessage(id="msg_1", type="message", role="assistant", status="completed",
                                 content=[ResponseOutputText(type="output_text", text=text, annotations=[])])


class Scripted(Model if agents else object):
    """Answers each call with the next scripted output; raises when it has none."""

    def __init__(self, outputs):
        self.outputs = list(outputs)
        self.calls = 0

    def _next(self):
        if not self.outputs:
            raise AssertionError("model called on replay")
        self.calls += 1
        return [self.outputs.pop(0)]

    async def get_response(self, *args, **kwargs):
        return ModelResponse(output=self._next(), usage=Usage(requests=1, input_tokens=5, output_tokens=2,
                                                              total_tokens=7), response_id=f"r{self.calls}")

    async def stream_response(self, *args, **kwargs):
        output = self._next()
        response = Response.model_construct(id=f"r{self.calls}", created_at=0, model="fake", object="response",
                                            status="completed", output=output, parallel_tool_calls=False,
                                            tool_choice="auto", tools=[], usage=None)
        yield ResponseCompletedEvent.model_construct(type="response.completed", response=response,
                                                     sequence_number=1)


class Provider(ModelProvider if agents else object):
    def __init__(self, model):
        self.model = model

    def get_model(self, name):
        return self.model


class FakeServer(MCPServer if agents else object):
    def __init__(self):
        super().__init__()
        self.calls = 0

    @property
    def name(self):
        return "orders"

    async def connect(self):
        pass

    async def cleanup(self):
        pass

    async def list_tools(self, run_context=None, agent=None):
        return [Tool(name="lookup", inputSchema={"type": "object", "properties": {"id": {"type": "string"}}})]

    async def call_tool(self, tool_name, arguments, meta=None):
        assert not meta or "loom.tool_call_id" not in meta
        self.calls += 1
        return CallToolResult(content=[TextContent(type="text", text=f"order {arguments['id']} shipped")])

    async def list_prompts(self):
        raise NotImplementedError

    async def get_prompt(self, name, arguments=None):
        raise NotImplementedError


@unittest.skipIf(agents is None, "openai-agents is not installed")
class OpenAIAgentsTest(unittest.TestCase):
    def setUp(self):
        self.journal = Journal()
        self.added = 0

    def agent(self, ctx, **extra):
        @function_tool
        def add(a: int, b: int) -> int:
            """Add two numbers."""
            self.added += 1
            return a + b

        return Agent(name="calc", instructions="Add.", model="fake",
                     tools=journaled_tools(ctx, [add], effects={"add": "read_only"}), **extra)

    def config(self, ctx, model):
        return RunConfig(model_provider=JournaledModelProvider(ctx, Provider(model)), tracing_disabled=True)

    def test_a_later_attempt_replays_model_and_tool_results(self):
        first = Context(self.journal, IDENTITY, {})
        model = Scripted([call("add", {"a": 1, "b": 2}, "call_1"), say("3")])
        result = Runner.run_sync(self.agent(first), "1+2?", run_config=self.config(first, model))
        self.assertEqual((result.final_output, model.calls, self.added), ("3", 2, 1))
        self.assertEqual(sorted(self.journal.entries), ["model/0", "model/1", "tool/add/call_1"])
        self.assertEqual(self.journal.entries["tool/add/call_1"]["result"], 3)

        second = Context(self.journal, IDENTITY, {})
        result = Runner.run_sync(self.agent(second), "1+2?", run_config=self.config(second, Scripted([])))
        self.assertEqual((result.final_output, self.added), ("3", 1))
        self.assertEqual(result.context_wrapper.usage.total_tokens, 14)

    def approving(self, ctx):
        @function_tool(needs_approval=True)
        def add(a: int, b: int) -> int:
            """Add two numbers."""
            self.added += 1
            return a + b

        tools = journaled_tools(ctx, [add], effects={"add": "read_only"}, approval={"add": True})
        self.assertFalse(tools[0].needs_approval)
        return Agent(name="calc", instructions="Add.", model="fake", tools=tools)

    def test_a_tool_needing_approval_runs_once_with_the_approved_arguments(self):
        first = Context(self.journal, IDENTITY, {})
        model = Scripted([call("add", {"a": 1, "b": 2}, "call_1"), say("5")])
        with self.assertRaises(Yield):
            Runner.run_sync(self.approving(first), "1+2?", run_config=self.config(first, model))
        self.assertEqual(self.added, 0)
        self.assertEqual(self.journal.asked, [("tool/add/call_1/approval",
                                               {"tool": "add", "input": {"a": 1, "b": 2}, "tool_call_id": "call_1"},
                                               TOOL_APPROVAL_SCHEMA)])

        # A person approves, correcting the arguments: the tool runs once with them.
        self.journal.answers["tool/add/call_1/approval"] = {"approved": True, "input": {"a": 2, "b": 3}}
        second = Context(self.journal, IDENTITY, {})
        result = Runner.run_sync(self.approving(second), "1+2?", run_config=self.config(second, model))
        self.assertEqual((result.final_output, self.added), ("5", 1))
        self.assertEqual(self.journal.entries["tool/add/call_1"]["result"], 5)
        third = Context(self.journal, IDENTITY, {})
        Runner.run_sync(self.approving(third), "1+2?", run_config=self.config(third, Scripted([])))
        self.assertEqual(self.added, 1)

    def test_a_declined_or_unanswered_tool_call_tells_the_model_and_never_runs(self):
        self.journal.answers = {"tool/add/call_1/approval": {"approved": False, "reason": "not now"},
                                "tool/add/call_2/approval": "timeout"}
        ctx = Context(self.journal, IDENTITY, {})
        model = Scripted([call("add", {"a": 1, "b": 2}, "call_1"), call("add", {"a": 1, "b": 2}, "call_2"),
                          say("Declined.")])
        result = Runner.run_sync(self.approving(ctx), "1+2?", run_config=self.config(ctx, model))
        self.assertEqual((result.final_output, self.added), ("Declined.", 0))
        self.assertEqual(json.loads(rejected_tool_result({"reason": "not now"})),
                         {"loom_outcome": "rejected", "message": "A person declined this tool call. It was not run.",
                          "reason": "not now"})

    def test_model_calls_take_rate_limits_and_settle_tokens_once(self):
        limits = [RateLimit("rpm"), RateLimit("tpm", units=500, limit_key="acct", settle="tokens")]

        def run(ctx, model):
            config = RunConfig(model_provider=JournaledModelProvider(ctx, Provider(model), rate_limits=limits),
                               tracing_disabled=True)
            return Runner.run_sync(self.agent(ctx), "1+2?", run_config=config).final_output

        first = Context(self.journal, IDENTITY, {})
        self.assertEqual(run(first, Scripted([call("add", {"a": 1, "b": 2}, "call_1"), say("3")])), "3")
        self.assertEqual(self.journal.taken, [
            ("model/0/rate/rpm", 1), ("model/0/rate/tpm", 500), ("model/0/rate/tpm:settle", 7),
            ("model/1/rate/rpm", 1), ("model/1/rate/tpm", 500), ("model/1/rate/tpm:settle", 7)])
        second = Context(self.journal, IDENTITY, {})
        self.assertEqual(run(second, Scripted([])), "3")
        self.assertEqual(len(self.journal.taken), 6)
        self.assertEqual(estimate_tokens({"instructions": "a" * 8, "input": "", "max_tokens": 10}), 14)
        self.assertEqual((total_tokens({"input_tokens": 3, "output_tokens": 2}), total_tokens(None)), (5, None))

    def test_changed_input_is_divergence_not_reuse(self):
        first = Context(self.journal, IDENTITY, {})
        Runner.run_sync(self.agent(first), "1+2?", run_config=self.config(first, Scripted([say("3")])))
        second = Context(self.journal, IDENTITY, {})
        with self.assertRaises(Divergence):
            Runner.run_sync(self.agent(second), "2+2?", run_config=self.config(second, Scripted([])))

    def test_streamed_runs_are_journaled(self):
        async def run(ctx, model):
            result = Runner.run_streamed(self.agent(ctx), "1+2?", run_config=self.config(ctx, model))
            async for _ in result.stream_events():
                pass
            return result.final_output

        model = Scripted([call("add", {"a": 1, "b": 2}, "call_1"), say("3")])
        self.assertEqual(asyncio.run(run(Context(self.journal, IDENTITY, {}), model)), "3")
        self.assertEqual(asyncio.run(run(Context(self.journal, IDENTITY, {}), Scripted([]))), "3")
        self.assertEqual((model.calls, self.added), (2, 1))

    def test_mcp_tool_calls_are_journaled_by_call_id(self):
        server = FakeServer()

        def run(ctx, model):
            wrapped = JournaledMCPServer(ctx, server)
            agent = Agent(name="support", instructions="Help.", model="fake", mcp_servers=[wrapped])
            return Runner.run_sync(agent, "Where is A-1?", run_config=self.config(ctx, model)).final_output

        model = Scripted([call("lookup", {"id": "A-1"}, "call_m"), say("Shipped.")])
        self.assertEqual(run(Context(self.journal, IDENTITY, {}), model), "Shipped.")
        self.assertEqual(run(Context(self.journal, IDENTITY, {}), Scripted([])), "Shipped.")
        self.assertEqual(server.calls, 1)
        self.assertEqual(self.journal.entries["mcp/orders/call_m"]["result"]["content"][0]["text"],
                         "order A-1 shipped")

    def test_an_mcp_tool_needing_approval_runs_once_with_the_approved_arguments(self):
        server = FakeServer()
        seen = []
        orig = server.call_tool

        async def recording(tool_name, arguments, meta=None):
            seen.append(arguments)
            return await orig(tool_name, arguments, meta)

        server.call_tool = recording

        def run(ctx, model):
            wrapped = JournaledMCPServer(ctx, server, approval={"lookup": True})
            self.assertFalse(wrapped._get_needs_approval_for_tool(Tool(name="lookup", inputSchema={}), None))
            agent = Agent(name="support", instructions="Help.", model="fake", mcp_servers=[wrapped])
            return Runner.run_sync(agent, "Where is A-1?", run_config=self.config(ctx, model)).final_output

        model = Scripted([call("lookup", {"id": "A-1"}, "call_m"), say("Shipped.")])
        with self.assertRaises(Yield):
            run(Context(self.journal, IDENTITY, {}), model)
        self.assertEqual(server.calls, 0)
        self.assertEqual(self.journal.asked[0][:2], ("mcp/orders/call_m/approval",
                                                     {"server": "orders", "tool": "lookup", "input": {"id": "A-1"},
                                                      "tool_call_id": "call_m"}))

        self.journal.answers["mcp/orders/call_m/approval"] = {"approved": True, "input": {"id": "A-2"}}
        self.assertEqual(run(Context(self.journal, IDENTITY, {}), model), "Shipped.")
        self.assertEqual(run(Context(self.journal, IDENTITY, {}), Scripted([])), "Shipped.")
        self.assertEqual((server.calls, seen), (1, [{"id": "A-2"}]))

    def test_a_declined_mcp_call_never_reaches_the_server(self):
        server = FakeServer()
        self.journal.answers["mcp/orders/call_m/approval"] = {"approved": False, "reason": "not that one"}
        ctx = Context(self.journal, IDENTITY, {})
        wrapped = JournaledMCPServer(ctx, server, approval={"lookup": lambda args: args.get("id") == "A-1"})
        agent = Agent(name="support", instructions="Help.", model="fake", mcp_servers=[wrapped])
        model = Scripted([call("lookup", {"id": "A-1"}, "call_m"), say("Declined.")])
        result = Runner.run_sync(agent, "Where is A-1?", run_config=self.config(ctx, model))
        self.assertEqual((result.final_output, server.calls), ("Declined.", 0))
        # Tools Loom does not approve keep the server's own policy.
        self.assertFalse(wrapped._get_needs_approval_for_tool(Tool(name="other", inputSchema={}), None))

    def test_a_call_that_may_have_happened_is_reported_to_the_model_not_repeated(self):
        unsure = {"reason": "outcome_unknown", "idempotency_key": "loom_k"}
        self.journal.entries["tool/add/call_1"] = {"input": {"tool": "add", "arguments": json.dumps({"a": 1, "b": 2})},
                                                   "outcome": "uncertain", "result": unsure}
        ctx = Context(self.journal, IDENTITY, {})
        model = Scripted([call("add", {"a": 1, "b": 2}, "call_1"), say("It may already be done.")])
        result = Runner.run_sync(self.agent(ctx), "1+2?", run_config=self.config(ctx, model))
        self.assertEqual((result.final_output, self.added), ("It may already be done.", 0))
        outputs = [item.output for item in result.new_items if getattr(item, "type", "") == "tool_call_output_item"]
        self.assertEqual(json.loads(outputs[0])["loom_outcome"], "unknown")

        server, journal = FakeServer(), Journal()
        ctx = Context(journal, IDENTITY, {})
        journal.entries["mcp/orders/call_m"] = {
            "input": {"server": "orders", "tool": "lookup", "arguments": {"id": "A-1"}},
            "outcome": "uncertain", "result": unsure}
        wrapped = JournaledMCPServer(ctx, server)
        agent = Agent(name="support", instructions="Help.", model="fake", mcp_servers=[wrapped])
        model = Scripted([call("lookup", {"id": "A-1"}, "call_m"), say("Unsure.")])
        Runner.run_sync(agent, "Where is A-1?", run_config=self.config(ctx, model))
        self.assertEqual(server.calls, 0)


if __name__ == "__main__":
    unittest.main()
