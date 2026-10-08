# Provider-reported model attribution

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

This D6 slice separates the configured model from the models named in retained
provider reports. It does not infer model identity from an alias, a token count,
the current configuration or an earlier event.

The host can retain identities beyond activity through the generic
[attempt-report command](attempt-reports.md). The activity convention below remains
an independent rolling observation.
The dashboard does not contact providers or require a parser for each model or
agent. The Claude CLI producer below is one optional Loom Code integration;
durable attribution work concerns generic host-supplied evidence, not additional
provider-specific integrations.

## Optional activity convention

Structured activity metadata may include:

```json
{
  "model": "configured-alias",
  "model_attribution": {
    "schema_version": 1,
    "scope": "invocation",
    "models": ["reported-main-model", "reported-helper-model"]
  }
}
```

The attribution object accepts exactly these three fields. It contains 1–8 unique
UTF-8 names of 1–160 bytes, no blank names, and at most 2048 encoded JSON bytes.
Names are sorted for display. Missing, malformed, oversized or unsupported data
stays Unknown without discarding otherwise valid token counts. No partial model
list is presented as complete. The native activity record's 4096-byte cap and
host redaction still apply; withheld records never become attribution evidence.

The activity table retains **Configured model** and adds **Reported models**.
Each token report shows the models associated with its own record. Multiple models
describe the invocation, including subagents; combined tokens are not assigned to
one model or split among models. Different reports remain separate events, even
when they repeat or disagree. There is no inferred attempt-wide winning model.

## Claude CLI profile

The initial producer reads model identities only from the keys of a top-level
`result.modelUsage` object. Supported result subtypes are `success`,
`error_max_turns` and `error_max_budget_usd`. Every model entry must be an object.
Crash, nested, unknown and oversized reports leave attribution unknown. Numeric
usage parsing retains its independent bounds; an attribution failure does not
discard valid numeric evidence. Empty numeric objects can identify a reported model
without establishing token counts.

This follows Anthropic's [usage guide](https://code.claude.com/docs/en/agent-sdk/cost-tracking),
checked September 22, 2026: `modelUsage` provides the model breakdown including
subagents. These are provider claims, not independently verified execution or
billing evidence. System-init configuration and assistant-message identities are
not interpreted in this slice. Other CLI providers remain Unknown. The existing
single-invocation profile and its limits still apply.

The adapter emits attribution only on the corresponding result record, including
when the executable subsequently fails. It does not copy it into synthetic agent
lifecycle events. Request/session IDs, prompts, tool arguments, reasoning, errors
and cost estimates remain excluded. No additional provider call is made.

## Retention and testing

Attribution in the activity convention uses the authorized rolling activity window.
Explicit host attempt reports separately retain identities with a revision audit. It can expire while token totals survive. Pause,
reconnect, search, attempt selection and read revocation use the existing activity
behavior. Truncated windows remain explicitly incomplete; historical activity is
never backfilled. Cross-attempt model aggregation and per-model counter allocation remain outside
this contract.

Manually start a sample on the dashboard and select **draft → Model and tool
activity**. Configured model says **Synthetic counts · no LLM**; its model report
lists **Synthetic drafter · no LLM** and **Synthetic helper · no LLM** under
Reported models. The token row lists the same pair once. Pause/resume and reload;
the row must not duplicate. Select review to see unavailable evidence. Older runs
keep Unknown. No recurring schedule needs to be enabled.

Qualification uses local executable CLI fixtures, including multiple reported
models, configured aliases, failed process exits, invalid bounds, unsupported
providers, escaping, redaction, reconnect, read revocation and mobile scrolling.
No live LLM or paid API is required.
