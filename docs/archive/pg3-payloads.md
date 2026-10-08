# PG-3: public payloads and private record limits

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

Single-message payload boundaries and a full retained activity window now fit
PostgreSQL's private record codec. The later [PG-3 qualification](pg3-qualification.md)
resolves the accumulated-history gap below with schema 7, and covers command
receipts and combined attempt evidence.

## Compatibility fixes

The public protocol retains its existing 1 MiB, 16,384-node and depth-24 budgets.
These apply to complete public messages, not to a bare input/output field. A
submission and its derived operation envelope are separate bounded messages.

The storage codec wraps native records, maps and map pairs in tagged JSON. Its
previous depth-48 limit rejected valid submitted input at nesting levels 21–23
once workflow metadata surrounded it. A retained 64-entry activity window with
valid, dense 4 KiB records could also exceed the private 100,000-node limit.

Private codec limits are now **depth 64** and **200,000 nodes**. The encoded row
and aggregate-input byte limit remains **4 MiB**. The existing JSON parser nesting
guard, map-size guard, canonical validation, safe integers, existing-atom decoding
and rejection of executable terms remain in force. No public validator limit,
SQL migration, tagged wire format or stored record is changed.

Existing encodings remain byte-identical and readable. Earlier binaries retain
the smaller acceptance limits, so they cannot read newly written records that
use the expanded depth or node range. This is an acceptance-bound change within
`loom-term-v1`, not a claim of downgrade compatibility.

## Coverage

`loom_pg_payload_tests` exercises the real protocol validator and record builders:

- Deepest accepted submitted input; the next nesting level is rejected.
- Largest accepted binary input, dense input array and per-step binary input
  within a full submission; the next byte/node is rejected.
- Private codec depth/node boundaries and rejection beyond them; byte and parser
  nesting caps still reject oversized data.
- A complete 64-entry activity row using individually valid records at their
  4 KiB limit. The test constructs the retained row directly, then stores it
  against a real completed attempt; ordinary append behavior has separate coverage.

The disposable database stage additionally verifies:

- Maximum submissions persist unchanged, survive explicit instance restart and
  retain submission identity on replay. Local worker capacity is paused for this
  test: a maximum submission may legitimately exceed the separately bounded
  operation envelope once workflow/step/dependency input is combined.
- Real operation callbacks return deepest, byte-maximum and node-maximum valid
  results. Workflow completion retains exact results in attempts and tasks across
  restart. Public query projections retain their own smaller display limits.
- An oversized private write rolls back a preceding valid write and counter
  allocation in the same transaction. Neither record nor the counter increment
  survives. The 4 MiB bound is not bypassed.

## Aggregate-history gap resolved in schema 7

The original diagnostic in `/tmp/loom-pg3-payload-history-gap.log` confirms
`invalid_store_value` for a task containing four individually valid failed results
with 1,048,000 output bytes each. Schema 7 now stores ordered history entries
separately, preserving every result and the exact native task record.

The same final audit separates workflow command receipts and oversized attempt
result fields (input, current result, frozen retry certificate and accounting).
The [consolidated qualification](pg3-qualification.md) records representation,
upgrade behavior, transaction/error audit and final evidence. Earlier evidence
below is retained as history of this first codec slice. PG-6 retained-history
performance and PG-5 offline migration remain separate gates.

## Test

Pure checks (no database or provider):

```sh
rebar3 eunit --module=loom_pg_payload_tests
```

Full PostgreSQL qualification on the qualified Linux workstation:

```sh
taskset -c 1-4 env ERL_FLAGS='+S 4:4 +sbt db' \
  python3 scripts/check_postgres_engine.py --output /tmp/loom-pg3-payload-check
```

Use a new output directory. The runner adds a `payloads` stage after fresh-VM
recovery, then runs native PostgreSQL parity and SDK tests. It creates and removes
its own disposable database. No LLM calls or live dashboard data are involved.

## Evidence

Before the codec change, `/tmp/loom-pg3-payload-before-2.log` records three failing
pure checks, including accepted nested workflow input and the dense activity
window. Afterward, all three pure tests pass.

`/tmp/loom-pg3-payload-4/report.json` passed on source SHA-256
`2821e5e2d8d47bc2b054f10c8a543a55f49b32eb7e4a8c5e31904acd2a1909fa`:
all four payload tests (8.19 seconds), foundation/store/engine/fresh-VM checks,
**176 native tests** with **170 PostgreSQL instance starts** (343.01 seconds), and
all **39 SDK tests** (11.99 seconds). Explicit Mnesia/direct ETS cases keep their
original backend. The fixed test runtime pins CPUs 1–4 and uses four Erlang
schedulers. This is functional evidence, not a throughput or memory benchmark.

Earlier database runs `payload-1`, `payload-2` and `payload-3` retain failures in the
new fixture's cleanup call, startup-capacity setup and query-result matching,
respectively. Those fixture errors were corrected without changing production
behavior beyond the codec budgets or weakening assertions.

The same source qualified **29 release stages**, **580 suite tests** and two fresh
consumer tests, including restore, packages and browser checks (94.63 seconds).
The initial release report had three Code-suite timing failures. All 65 Code tests
passed when repeated with the same seed `587940` and unchanged deadlines; the
remaining stages then passed. `/tmp/loom-pg3-payload-results.json` joins the source-
matched evidence from `/tmp/loom-pg3-payload-release/report.json` and
`/tmp/loom-pg3-payload-release-remaining/report.json`, retaining the initial failure.
The release regression uses Mnesia/ETS; the separate PostgreSQL profile establishes
the SQL evidence above. Neither changes the live preview.
