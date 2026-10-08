# OpenCode step token reporting

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

This is an optional Loom Code producer integration. The dashboard accepts generic
host-supplied step reports; OpenCode support and further provider parsers are not
[D6 completion requirements](dashboard-roadmap.md#d6--agent-operations-and-product-extensions).

Loom Code reads bounded counters from OpenCode CLI `step_finish.part.tokens` and
the dashboard displays them with scope **step**. The part must be a `step-finish`
object. No complete invocation report or retained absolute measurement is inferred.

## Source profile and mapping

The source profile was checked on September 22, 2026 against OpenCode **v1.2.27**:

- [CLI JSON events](https://github.com/anomalyco/opencode/blob/v1.2.27/packages/opencode/src/cli/cmd/run.ts): step-finish parts are emitted for the active session; child-session parts are filtered out.
- [Step schema](https://github.com/anomalyco/opencode/blob/v1.2.27/packages/opencode/src/session/message-v2.ts): input, output, reasoning and cache read/write counts belong to the step part.
- [Usage normalization](https://github.com/anomalyco/opencode/blob/v1.2.27/packages/opencode/src/session/index.ts): normalized input excludes cache reads/writes.
- [Step production](https://github.com/anomalyco/opencode/blob/v1.2.27/packages/opencode/src/session/processor.ts): finish-step records carry that step's normalized usage.

| OpenCode field | Dashboard counter |
| --- | --- |
| `input + cache.read + cache.write` | Input, inclusive of cache |
| `cache.read` | Cached input |
| `cache.write` | Cache write input |
| `output` | Output |
| `reasoning` | Reasoning output, separately reported |

Each component must be an integer between zero and 9007199254740991; sums must
also fit that range. Missing, negative, fractional, nonnumeric or overflowing
dimensions stay unknown. In particular, input is unknown if either cache component
is missing; no default zero is invented. Other valid dimensions survive. This is
the CLI's reported evidence: upstream normalization may itself have substituted
zero for missing provider data, and Loom cannot recover that distinction.

`cost`, `total`, session/part IDs, text, reasoning content and arbitrary fields are
ignored. Configured model remains configuration; step usage does not identify a
reported model. There is no new provider request or price calculation.

## Coverage and lifecycle

The shared [activity convention](model-activity.md) now accepts `step` alongside
`turn` and `invocation`. Each row keeps its own sequence and scope. Repeated reports
remain separate events, not deduplicated calls or additive totals. The dashboard
explains that step reports may omit other calls and subagents. Counts are emitted
as received, even if the CLI subsequently fails or cannot provide a valid final
response. A finished model step does not establish successful operation completion.

OpenCode's CLI does not establish complete attempt coverage. Its
[retained measurement](attempt-measurements.md) remains Unknown; the adapter never
upgrades a single terminal step or sum of steps into an absolute attempt report.
Custom agents that launch additional work also remain responsible for their own
complete measurements. Capturing one visible step cannot prove hidden calls absent.

Activity requires native append authority and host redaction. Withheld metadata
does not become evidence. The existing 64-record window, 1024-record capture cap,
pause, reconnect and revocation behavior still apply. Reports are not backfilled
or reconstructed after expiry. No native schema or financial settlement changes.

## How to test

From the repository root:

```sh
python3 scripts/check_code_inspection.py --artifacts-dir /tmp/loom-opencode-check
```

Choose a new directory each time. The isolated consumer runs deterministic local
Codex, Claude and OpenCode executable fixtures through real coding workflows and
the same native activity/dashboard contract. The OpenCode row contains **123 input,
16 cached input, 7 cache-write input, 11 output and 2 reasoning output**, scope
**step**. Its retained attempt report and workflow input total stay Unknown.
The saved `opencode/model-activity.html` contains the rendered activity evidence;
patches/checksum manifests are retained alongside it.

In an actual OpenCode coding host, select **plan/code/review → Model and tool
activity → Reported token usage**. This development fixture does not call an LLM
or populate the live preview. The current non-coding preview still emits its
explicitly synthetic sample reports. No live OpenCode/provider version is claimed
qualified by source inspection and deterministic tests alone.
