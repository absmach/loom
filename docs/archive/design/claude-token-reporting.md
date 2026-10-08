# Claude CLI token reporting

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

This D6 slice extends Loom Code's existing `:claude` CLI profile to the retained
measurement contract. It uses the existing local executable, with no new model API
client, credentials, scheduler or native engine fields. Codex reporting is unchanged.
Qualification uses synthetic executable fixtures, not a live Claude account.

## Source and mapping

Checked Anthropic's [usage guide](https://code.claude.com/docs/en/agent-sdk/cost-tracking)
and [CLI stream documentation](https://code.claude.com/docs/en/headless) on 2026-09-21.
The final `result.modelUsage` contains per-model counts including subagents; the
top-level `usage` omits subagents. Assistant-message counts are not whole-invocation
totals. A crash's `error_during_execution` result can carry zeroed counters.
These documented distinctions motivate the conservative parser below.

For a single top-level result, accept a nonempty map of at most 64 model entries.
Every entry must be an object. Each dimension requires all of its source fields
in every model entry, with nonnegative JSON-safe integers and a JSON-safe sum:

| Loom counter | Sum across every model entry |
| --- | --- |
| `input_tokens` | `inputTokens + cacheReadInputTokens + cacheCreationInputTokens` |
| `cached_input_tokens` | `cacheReadInputTokens` |
| `cache_creation_input_tokens` | `cacheCreationInputTokens` |
| `output_tokens` | `outputTokens` |

Input is normalized to include cache reads and writes. Those separate cache
dimensions must not be added to input again. A missing/invalid cache field makes
normalized input unknown even if uncached input exists. Other complete dimensions
remain available. Never sum a partial subset of model rows or substitute the
main-loop `usage` object. Reasoning output remains unknown. Provider model names do not enter measurements. The subsequent
[model attribution slice](model-attribution.md) allows bounded identities in activity;
cost estimates and extra payload fields remain excluded.

The accepted result subtypes are `success`, `error_max_turns`, and
`error_max_budget_usd`. Other subtypes, especially crash results, remain unknown.
Results with a non-null `parent_tool_use_id` are not invocation reports. Activity
labels retain the operation's failure status independently of numeric reporting.
The activity report's scope is `invocation`; its configured-model label still does
not establish which models actually ran. The optional attribution object separately
records invocation model identities; tokens are not allocated to individual models.

## Retention and ambiguity

Publish a terminal report while the operation is active, then repeat it idempotently
at process exit. A nonzero process exit alone does not discard received usage.
More than one top-level result or initialization, withheld framing, timeout or output
overflow makes the absolute report unknown; after an earlier report this uses the
existing sticky conflict behavior. Missing terminal data stays unknown. Streaming
input, session resets, background work after the final report, late updates and
provider-version guarantees are outside this single-invocation profile.

This is unverified provider-reported usage, not financial settlement. Existing
measurement authorization, bounds, persistence and lifecycle apply unchanged.
Other CLI providers/custom commands still need their own validated token parser.

## Dashboard and testing

**Cache write input** appears in retained attempt reports, workflow totals and
rolling activity reports. Older reports without this field remain Unknown. Token
tables scroll within their panel on narrow screens; keyboard arrow keys can scroll
the focused table region. The dashboard host's existing manual sample now emits
synthetic cache writes of **7**, already included in input **123**. Cached reads
remain **0**, output **11**, and reasoning output Unknown. No recurring schedule
or live model is needed.

Manual check: **Start a sample run → draft → Retained token report**, then expand
**Workflow token usage** below Approval history. Check the cache-write row, reload,
and inspect Model and tool activity. At mobile width, focus the token table and
scroll horizontally. This tests the shared UI with synthetic non-coding data.

Run `mix test test/provider_stream_test.exs test/cli_agent_test.exs` from
`packages/loom_code` for the real executable parser path, or
`python3 scripts/check_code_inspection.py` from the root for both Codex and Claude
fixtures through native storage and the same dashboard renderer. Tests cover
multiple models, cache normalization, missing/invalid dimensions, integer overflow,
zero, ignored private data, crash reports, duplicate terminals, failed CLI exits
and unavailable activity capture. They do not certify a live Claude CLI version.
