# Loom Airlock adapter

Independent HTTP worker integration for Airlock sessions and model gateway usage.
See [runtime admission](../../docs/runtime-admission.md) for configuration, authority,
recovery, maintenance, qualification boundaries and the companion Airlock change.
The [internal accounting reference](../../docs/internal/execution-accounting.md)
explains ownership, session/call lifecycles, product acknowledgements and recovery
across the execution and commercial ledgers.

- `Loom.Airlock.Operation`: durable session intent, workspace/stream handling and
  observed cleanup, with inspection-only restart recovery.
- `Loom.Airlock.Gateway` and `GatewayHost`: fenced call admission, stable reservations
  and a durable capture outbox, including retryable product settlement acknowledgement
  and definitive no-start rejection callbacks. Provider/product verification stays host-owned.
- Shared rate limits: an admission grant's `rate_limits` take units from Loom's
  limiters with the reservation; a short bucket refuses the call with a 429 and
  `retry-after` before forwarding, and `settle: :tokens` follows real usage.
- `Loom.Airlock.Maintenance`: bounded recovery through normal durable schedules.

The library needs the sibling Airlock checkout with the S4 changes; set
`LOOM_AIRLOCK_PATH` to override it. It uses no Loom engine modules at runtime.
Tests use deterministic local processes and a loopback model-provider fixture;
no paid provider calls or production sandbox qualifications are implied.

Trusted host handlers can use a callback plan:

```elixir
def prepare(_envelope), do: {:ok, %{mode: :callback, spec: session_spec(), timeout_ms: 60_000}}
def perform(envelope, session, control) do
  # Check authority before effects and persist product evidence before returning.
  true = Loom.Client.Worker.Runtime.allowed?(control)
  run_one_operation(envelope, session)
end
```

`perform/3` returns the same completion map as a command handler's `result/3`.
Loom owns task cancellation/deadline, session renewal and observed cleanup; the
handler owns product meaning and durable evidence. A failed or lost callback stays
unresolved until evidence permits recovery. Handlers must not start a competing
retry loop or detached work that survives their session.
