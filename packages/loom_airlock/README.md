# Loom Airlock adapter

Independent HTTP worker integration for Airlock sessions and model gateway usage.
See [runtime admission](../../docs/runtime-admission.md) for configuration, authority,
recovery, maintenance, qualification boundaries and the companion Airlock change.

- `Loom.Airlock.Operation`: durable session intent, workspace/stream handling and
  observed cleanup, with inspection-only restart recovery.
- `Loom.Airlock.Gateway` and `GatewayHost`: fenced call admission, stable reservations
  and a durable capture outbox. Provider/product verification stays host-owned.
- `Loom.Airlock.Maintenance`: bounded recovery through normal durable schedules.

The library needs the sibling Airlock checkout with the S4 changes; set
`LOOM_AIRLOCK_PATH` to override it. It uses no Loom engine modules at runtime.
Tests use deterministic local processes and a loopback model-provider fixture;
no paid provider calls or production sandbox qualifications are implied.
