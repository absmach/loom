# Model and tool activity

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

The D6 activity slice gives each selected attempt a readable view of retained
agent/model/tool events and individual token reports. It uses the existing
authorized, host-redacted activity stream. No engine schema, storage migration,
new endpoint or product dependency is needed.

Deployers supply this convention through the public activity API. A new agent name
requires no dashboard parser or registration: the host normalizes its evidence and
owns authentication, provider calls and redaction. Loom Code's CLI adapters below
are optional producer examples, not dashboard dependencies or coverage requirements.

## Optional metadata convention

An activity record may contain this JSON metadata:

```json
{
  "provider": "codex",
  "model": "host-configured-model",
  "stage": "plan",
  "execution": {
    "schema_version": 1,
    "category": "model",
    "status": "completed",
    "usage": {
      "scope": "turn",
      "input_tokens": 123,
      "cached_input_tokens": 0,
      "output_tokens": 11
    }
  }
}
```

`execution` accepts exactly `schema_version`, `category`, `status`, and optional
`usage`. Categories are `agent`, `model`, `tool`; statuses are `started`,
`completed`, `failed`, `cancelled`. Unknown schemas/fields are not interpreted.
Provider, configured model and stage are optional UTF-8 labels of 1–160 bytes;
missing/invalid labels display Unknown. The configured model does not establish
which model the provider actually used. Optional [model attribution](model-attribution.md)
records bounded invocation model identities separately in `model_attribution`. These
fields remain host-owned JSON, not native engine enums. Old unstructured activity stays readable as before.

Usage has `scope` (`step`, `turn` or `invocation`) and one or more of `input_tokens`,
`cached_input_tokens`, `cache_creation_input_tokens`, `output_tokens`, `reasoning_output_tokens`. Each is an
integer from zero through 9007199254740991. Unknown fields or invalid values make
the dashboard's usage report unavailable; they do not change operation outcomes.
Each missing field stays Unknown; an explicit zero remains zero. Scope describes
the producer's report, not an independent verification of its coverage.

All fields pass through the configured host redactor before storage. A withheld
record is never interpreted as structured evidence. The dashboard escapes text
and uses only currently authorized activity for the exact workflow/step/attempt.
Metadata is still subject to the existing whole-record 4096-byte limit.

## CLI adapters

Loom Code classifies the public lifecycle labels it already allowlists, without
copying commands, arguments, request/session IDs, tool output, errors or reasoning text.
The Claude result parser separately allowlists bounded reported model identities.
Known failed tool statuses and nonzero command exits appear as failed tool events.
Stage accompanies every classified event; model is the configured value, if any.

The initial numeric parser supports only Codex CLI `turn.completed.usage`, as
documented in [official OpenAI documentation](https://learn.chatgpt.com/docs/non-interactive-mode)
(checked 2026-09-21). It copies bounded input, cached-input, output and reasoning-output counters and
labels their scope `turn`. The [Claude CLI extension](claude-token-reporting.md)
uses final per-model totals with scope `invocation`, normalizes cache-inclusive
input and preserves cache writes separately. The [OpenCode CLI extension](opencode-token-reporting.md)
normalizes individual step counters with scope `step`, leaving complete attempt
usage unknown. Mistral, Antigravity and custom commands retain unknown usage until a
separately validated parser is implemented. Reports are captured
as they arrive, including if the CLI later exits unsuccessfully. No model calls,
account credentials or API billing are required by the qualification fixtures.

Selected CLI events with exact identity now separately feed the
[retained span contract](provider-spans.md). This does not change the activity
summary's event-count semantics or reconstruct spans from its retained log tail.

## Coverage and accounting boundaries

The view groups retained events by provider, configured model, reported model set,
stage, category and status. Counts are **events**, not unique calls: provider messages can contain
multiple tool blocks and reports can repeat. Token reports retain their activity
sequence and scope; they are never summed, priced or used to settle reservations.
The UI does not assert that cached/reasoning values are additive to other fields.

Only the last 64 activity records remain, with capture stopping at 1024 per attempt.
Pause freezes the selected window; search and level filters affect the raw activity
list below it. Gaps, a truncated prefix, exhausted capture or an invalid forward
cursor mark the summary incomplete. Reload/reconnect cannot reconstruct expired
records. Selecting another attempt or losing read authority clears the old view.

Verified charges, corrections and outstanding reservations remain in the native
budget ledger and existing Operation budget/cohort Usage views. A successful
provider turn does not establish operation success; a failed attempt can still
have usage. The next [retained measurement slice](attempt-measurements.md) supplies
separate absolute attempt reports and workflow token totals across retries/repairs;
this rolling view remains unsummed. Generic late/corrected reporting and longer-lived
attribution are separate future extensions, not requirements of the
[closed D6 profile](../d6-qualification.md).
Additional provider parsers belong to deploying applications.

## Checking the view

The dashboard host's manually started sample runs use a local process and emit
explicitly labelled **Synthetic counts · no LLM**. Start one sample, select
`draft`, then inspect Model and tool activity above Live activity. The fixture
has a failed tool event and one report (123 input, 0 cached input, 7 cache-write input, 11 output,
unknown reasoning output). Pause/resume, filter raw activity and reload; one
report remains one report. Select `review`: no token report means Unknown.
Older preview runs are not backfilled and no schedules need to be enabled.

The isolated Code/dashboard consumer runs a local executable through CLIAgent,
stores its allowlisted report through native activity, then renders this same
panel. Host/browser tests exercise the non-coding producer, pause, reconnect,
step changes, mobile overflow and read revocation. Unit tests cover malformed
metadata, unknown usage, explicit zero, escaping, failed CLI exits and retention.
