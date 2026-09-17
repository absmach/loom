# Durable operation budgets and verified usage

Status: implemented D3 checkpoint, 2026-09-17. Opt-in integer microunit accounting
uses the same durable attempts and authorization boundary as operation capacity.
It does not call providers, price tokens or infer monetary cost from model names.

## Host configuration

```elixir
{Loom,
 id: "budgeted-workflows",
 storage: :mnesia,
 budget_microunits: 1_000_000,
 operations: %{
   {"draft", "1"} => %{
     module: Product.Draft,
     options: %{},
     effect: :billable,
     reserve_microunits: 100_000
   }
 },
 authorization: %{module: Product.Policy, options: %{}}}
```

Budgeting is disabled when `budget_microunits` is omitted. When enabled, every
registered operation that becomes ready needs an explicit `reserve_microunits`,
including an explicit zero for free work. Instance budgets, reservations and usage
are integers in 0..9,007,199,254,740,991. Floating-point values are rejected. The host
owns the single denomination and its price/unit conversion; there is no exchange
rate, currency symbol or token-to-money conversion in the engine. Do not reinterpret
a persisted instance's microunit denomination after restart.

The workflow definition's existing `limits.max_cost_microunits` is enforced when
budgeting is enabled. Both ceilings must cover already verified usage plus unresolved
reservations plus the proposed reservation. Instance startup configuration owns the
current instance ceiling; the workflow definition and each admitted reservation are
persisted. Changing the configured reserve affects new attempts only.

Legacy `capacity.global_budget`, `project_budgets` and `report_cost` are a separate
legacy cost ledger, not this microunit contract. No amounts are copied between them.

## Admission and settlement

Budget admission runs inside the transaction that creates the queued attempt and
capacity reservation. Insufficient instance/workflow budget, an unconfigured reserve,
or unknown older accounting creates a denied attempt and `operation_budget_denied`
event without adapter invocation or an outstanding-operation slot. There is no
implicit queue, retry or resume. Workflow submission itself remains accepted;
individual operations are admitted when ready.

An admitted operation receives `envelope.budget.reserved_microunits`. This exact
budget binding survives remote submission and inspection with the original intent.
It is a host-enforced execution allowance, not proof that an external provider will
honor a billing ceiling. The host must bound billable work at its own boundary.

The result schema optionally carries `usage_microunits`. To settle it, the engine
requires a correlated terminal result (`completed`, `failed`, `cancelled` or verified `safely_retryable`), a
`receipt_ref`, accepted outcome authority and the separate current host
`settle_usage` permission. That policy receives the original envelope plus `result`
and must verify the receipt and final total amount. Even zero requires verification.
Running, uncertain and retry-safe observations cannot settle usage.

The verified amount and private receipt persist with the attempt. Settlement replaces
the reservation with total usage exactly once; it is not an additive report. A verified
amount above the reservation is retained as an overrun and the full amount counts
against subsequent admissions. A later usage correction/refund command is not provided.
Final usage receipts must include every cost for that attempt, not a partial sample.

Missing/rejected usage remains unknown and retains the entire reservation even when
the operation completes or is cancelled. Undispatched queued work releases on
cancellation/restart; a committed intent with no result stays reserved. Budget and
operation-capacity release are independent: terminal work can free its operation
slot while its unknown usage still reserves budget. Replay never charges or releases
twice. Charges are cumulative; new workflow IDs and restarts do not reset instance spend.

## Explicit late usage checks

The existing `reconcile` command can inspect a settled attempt with a pending budget
reservation as well as a suspended uncertain operation. It reuses the scoped command,
revision/idempotency checks, pinned adapter, five-second supervised inspection, eight
concurrent checks and 32-check attempt ceiling. Hosts continue to opt into inspection
and the dashboard's `reconcile` action explicitly.

For terminal attempts, a usage-only check preserves task status, accepted output,
workflow state and gate candidate/evidence. It records usage evidence and audit history
without invoking execution or resuming work. An interrupted check is recorded on
restart and is not repeated. A fresh command can check again. Rejected/missing usage
keeps the reservation while accepted operation evidence remains unchanged.

The dashboard offers **Check usage** for these attempts and displays unknown versus
verified zero usage, historical reservation/limits, denied admission and overruns.
Public projections expose no receipts or other scopes' occupancy. `budget` appears
in attempt summaries and `Loom.attempt/5`: `status` (`not_configured`, `reserved`,
`released`, `settled`, `overrun`, `denied`), known usage, admission reservation/limits,
reason and `usage_check_available`. Numeric unknown values are `null`, never zero.

## Recovery and qualification limits

Mnesia records are the accounting source of truth. ETS remains ephemeral. No parallel
volatile counter or decrement can replenish budget on restart. Admissions scan scoped
attempt records under the store transaction; this is not fleet throughput/index/retention
qualification. Verified charges and unresolved reservations must not be evicted to
reclaim budget. Administrative budget reset, invoice correction, currency migration
and storage-loss recovery need separate qualified commands.

Enabling a finite budget over older dispatched attempts with no accounting blocks
new admission with `budget_history_unknown`; their usage cannot be inferred as zero.
The current interface cannot backfill those older records. Use a fresh budgeted instance
for new workloads; production accounting import/restore remains unqualified. Explicitly
disabling the budget removes its admission check; re-enabling cannot erase persisted
charges and fails closed on new unaccounted history.

Native tests cover competing admissions on ETS/Mnesia, instance/workflow ceilings,
unknown/zero/overrun usage, result bounds, separate revoked settlement authority,
replay, legacy accounting and interrupted usage checks. SDK and LiveView exercise the
same boundary. Three separate host VMs verify reservations across abrupt exit, receipt
settlement, and persistence of both charges and pending reservations across another
abrupt exit. Fixtures use test microunits and no provider calls. Browser checks cover
keyboard confirmation, accepted draft/gate preservation, reload and mobile layout.

Delayed retry and fixed-DAG repair guards now preserve these charges and admissions.
D3 remains open for accounting/history lifecycle qualification, production external
delivery/fencing and standalone accounting import. Explicit continuation/retry and
the quiescent full backup/restore profile are now qualified.

## Explicit retry

[Explicit retry](explicit-retry.md) preserves the superseded attempt's charge or
unknown reservation and admits a new reservation for the new attempt. A retry-safe
certificate alone does not settle unknown usage. Separate `settle_usage` authority
must verify the final total; usage-only checks can also settle a superseded attempt
later without changing its retry certificate or newer task/output evidence.
