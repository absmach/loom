# CLI provider span mappings — UX-05

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

2026-09-27. Loom Code's `CLIAgent` now feeds recognized provider events into
`ProviderSpans`, which reports through the public `Loom.Span.report/2` API. The
engine and dashboard remain provider-independent. Existing command arguments,
permissions, result decoding and execution ownership are unchanged.

## Supported evidence

| Provider | Identity and boundaries | Timing | Parentage |
| --- | --- | --- | --- |
| Codex | Thread ID + item ID; matching `item.started` / `item.completed` for command, MCP, file-change and web-search items with recognized outcomes | Adapter observation of each event | None supplied; root span |
| Claude tools | Session ID + each `tool_use.id` / `tool_result.tool_use_id`; every block is processed separately | Adapter observation of each event | Matching recorded model message, or an explicit retained `parent_tool_use_id`; unknown explicit parent is skipped |
| Claude model messages | Main-session `stream_event.message_start` with message ID through its ordered `message_stop` | Adapter observation of message streaming | Root; subagent partial-message streams are unsupported |
| OpenCode tools | Matching envelope/part session plus message, call and part IDs; terminal tool state with both `time.start` and `time.end` | Producer timestamps | None supplied; root span |
| Mistral / Antigravity / custom command | No qualified span mapping | Unavailable | Unavailable |

Claude model-message capture requires the host to configure
`extra_args: ["--include-partial-messages"]`. It is opt-in because extra streaming
output consumes the existing bounded process-output budget. Without it, tool spans
still work. A model-message interval covers receipt of response events, not the
whole API request, time to first token or model compute. A tool can outlive the
message that requested it; parentage does not mean interval containment.
Codex turns can contain multiple calls and tools, and OpenCode step parts do not
provide qualified individual model-call boundaries; neither is relabeled as a
model span. These mappings do not establish complete call coverage or child runs.

## Clock contract

The additive `adapter_observed_unix_ms` clock is accepted by the existing version 1
span snapshot. It records the adapter's wall clock when a complete JSON line reaches
the callback, before synchronous activity/report writes. It includes stream
buffering, delivery and consumer backpressure. Dashboard rows say **observed**;
the inspector says **Observed CLI interval** and explicitly distinguishes this
from provider execution time. `producer_unix_ms` retains its original meaning and
rows say **reported**. The clock is immutable for a span. Reversed clocks remain
unmeasured and out-of-axis timestamps remain unplotted.

No completion is synthesized on process exit, successful result decoding, timeout,
cancellation, activity failure or engine settlement. A completion without an
observed start produces no observed interval. OpenCode's terminal snapshot can
stand alone because it contains both explicit producer endpoints.

## Identity, privacy and bounded state

Each CLI invocation has a fresh random HMAC namespace. Provider correlation IDs
are checked as nonblank UTF-8 strings up to 256 bytes, then mapped to opaque local
span IDs. Raw IDs, tool names, commands, inputs, outputs, prompts, reasoning and
provider errors do not enter retained span reports. Labels are fixed category
names. Parent links use the same opaque namespace. These IDs do not correlate
across invocations, attempts or runs.

Only accepted records enter correlation state, bounded to 64 spans. Duplicate
starts do not move the first observation; repeated terminal observations do not
move the finish. Conflicting outcomes stop further capture without replacing the
retained report. New spans over the limit are skipped while accepted open spans
can still close, subject to the native shared capture budget. Capture rejection
or exceptions stop span reporting without failing the agent or stopping numeric
usage parsing. A withheld oversized/invalid-UTF-8 line disables further span pairing;
previously open spans stay unknown. The existing owner, authorization, redaction,
depth and native retention checks still apply.

Claude results must match the session and parent-tool context of their start.
A second model-message start before the first stop makes message pairing ambiguous;
no subsequent model stop is guessed. Explicit JSON null is treated as a root parent,
including in the existing Claude usage/attribution parser. Unknown formats remain
unreported; arbitrary activity labels are never reconstructed into spans.

## Source audit and validation boundary

Protocol references checked 2026-09-27:

- [Codex non-interactive JSON output](https://learn.chatgpt.com/docs/non-interactive-mode)
  documents item lifecycle events and IDs. It does not supply per-item execution
  timestamps in the illustrated stream; our observed-clock semantics are explicit.
- [Claude streaming output](https://code.claude.com/docs/en/agent-sdk/streaming-output)
  documents main-session message event ordering and complete-message relationships.
  [Tool result identities](https://platform.claude.com/docs/en/agents-and-tools/tool-use/handle-tool-calls)
  provide explicit tool correlation; [CLI reference](https://code.claude.com/docs/en/cli-reference)
  documents the optional partial-message flag.
- OpenCode public source revision `b471c2b4495747353af768fbf2e0790c9d820ce2`:
  [CLI terminal tool emission](https://github.com/anomalyco/opencode/blob/b471c2b4495747353af768fbf2e0790c9d820ce2/packages/opencode/src/cli/cmd/run.ts)
  and [tool state types](https://github.com/anomalyco/opencode/blob/b471c2b4495747353af768fbf2e0790c9d820ce2/packages/sdk/js/src/v2/gen/types.gen.ts).

Qualification uses deterministic executable JSON streams through the real bounded
CLI process and an executing native Loom worker, not paid/live agent calls.
It covers fragmented framing, concurrent calls, duplicates, missing boundaries,
private-field exclusion, parentage, clock provenance, redaction, failed CLI exits,
truncated lines and usage independence. This establishes supported format behavior,
not live compatibility with every installed or future provider version. The
existing dated live-provider qualification is unchanged.
