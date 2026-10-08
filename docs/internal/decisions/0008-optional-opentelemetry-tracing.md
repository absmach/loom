# ADR 0008 — Add optional OpenTelemetry tracing alongside existing metrics

**Status:** Accepted; implemented
**Date:** 2026-09-19
**Related:** [API telemetry](../../archive/design/api-telemetry.md),
[D4 qualification](../../archive/d4-qualification.md),
[embedded implementation backlog](../../archive/design/embedded-implementation-plan.md)


> Status update, 8 October 2026: Optional OpenTelemetry propagation and execution spans ship in `loom_trace`. See [Execution primitives](../../execution-primitives.md).
> The original decision context and acceptance criteria below are retained as history.

## Context

Loom currently provides opt-in API counters and latency histograms for 18 native
operations. These observations live in bounded ETS state, appear in the dashboard
through an authorized SDK query, and support Prometheus text exposition. They
reset on instance-supervisor or VM restart. The host owns scrape identity,
historical metric storage and alerting.

Durable workflow outcomes, attempts, receipts, usage and recovery evidence live in
Mnesia. Captured attempt activity is a separate bounded diagnostic surface. None
of these features currently produces an OpenTelemetry trace connecting a host
request, Loom dispatch, a remote executor and its downstream service calls.

OpenTelemetry supplies instrumentation, context propagation and export standards.
It is not itself a telemetry storage or visualization backend. The Erlang/Elixir
implementation currently lists traces as stable and metrics/logs as development;
recheck that status when choosing dependencies.

## Decision

Keep the current metrics, authorized SDK/dashboard observations and Prometheus
export. Add an optional OpenTelemetry tracing integration as a separate delivery
slice before broader remote-executor deployment qualification. This does not
reopen D4 or replace D5's next bulk-operation checkpoint.

The host will opt into tracing and own SDK/exporter configuration, sampling,
resource identity, credentials and the telemetry backend. A Collector may receive,
process and forward traces, but an embedded Loom installation must not require
a Collector or external observability service to run. Exact package boundaries,
dependency versions and configuration APIs remain implementation decisions.

Preserve three distinct responsibilities:

| Surface | Purpose and authority |
| --- | --- |
| Existing API metrics | Aggregate call counts, outcomes and latency; best-effort observations with a bounded local lifetime |
| Optional traces | Correlate individual calls and execution attempts across processes/services; sampled diagnostic evidence |
| Durable workflow records | Authoritative state, receipts, accounting and recovery decisions under the qualified persistence contract |

Missing traces, sampling decisions or exporter failure must never change execution,
replenish budgets, imply completion, authorize replay or erase durable evidence.

## Initial tracing scope

- Instrument public API calls, dispatch and operation attempts with clearly
  defined span boundaries. API acceptance and eventual workflow completion are
  different observations.
- Propagate context explicitly across BEAM process and remote transport
  boundaries. Host-owned HTTP, database and provider instrumentation can extend
  the trace into downstream work.
- Correlate retries, delayed work and resumed attempts using explicit attempt
  identity and span links where appropriate. Do not hold one process-bound span
  open for an entire workflow that may wait for days or survive a VM restart.
- Define any persisted correlation metadata, its bounds, retention and upgrade
  behavior before adding it to durable records. Trace metadata must not change
  command identity, receipt bindings or replay semantics.

## Export and data boundaries

Use bounded queues and batch export outside storage transactions and workflow
coordination. Define overflow/drop and shutdown behavior; telemetry must not wait
indefinitely for a backend or accumulate unbounded memory. Disabling tracing or
losing the exporter must preserve the original API result and execution behavior.

Treat incoming trace context as untrusted correlation data, never authorization.
The host controls export destinations and tenant visibility; an external trace
backend does not inherit Loom's dashboard/query authorization automatically.
Do not export prompts, payloads, credentials, receipt contents or raw exception
text by default. Allowlisted identifiers may aid trace correlation under host
policy, but must not become unbounded metric labels. Bound attributes and baggage;
do not propagate arbitrary host metadata by default.

## Qualification gates

1. Trace a deterministic host request through submission, dispatch, a remote
   executor and a downstream fixture, verifying parent/link relationships and
   distinct retry attempts without invoking paid providers.
2. Check delayed execution, cancellation, failure, replay, lost completion and
   restart correlation without changing their durable outcomes. Missing context
   must remain a valid operating condition.
3. Verify scope/export policy, attribute bounds and sensitive-data exclusion;
   malformed incoming context must not become authority or break execution.
4. Exercise disabled tracing, sampling, exporter failure and queue saturation.
   Measure overhead and bounded memory with tracing enabled and disabled against
   one candidate, preserving existing API metric semantics and release checks.

The first slice does not replace metrics with OpenTelemetry metrics, introduce a
general log-export pipeline, add a hosted tracing backend, or make the dashboard
depend on external traces. Those are separate decisions if requirements justify
them.

## Alternatives considered

Keeping only API metrics would preserve simplicity but leave cross-service
latency and causality difficult to inspect. A proprietary trace protocol would
add integration work for hosts. Making OpenTelemetry infrastructure mandatory
would add deployment requirements to every embedded installation. Optional
standard tracing provides interoperability while retaining local operation.

## References reviewed on 2026-09-19

- [OpenTelemetry purpose and backend boundary](https://opentelemetry.io/docs/what-is-opentelemetry/).
- [Erlang/Elixir implementation status](https://opentelemetry.io/docs/languages/erlang/).
- [Erlang/Elixir context propagation](https://opentelemetry.io/docs/languages/erlang/propagation/).
- [Collector responsibilities and optional deployment](https://opentelemetry.io/docs/collector/).

These references describe available standards and tooling; Loom tracing remains
planned until the implementation and qualification gates above pass.
