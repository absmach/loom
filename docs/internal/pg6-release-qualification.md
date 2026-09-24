# PG-6 PostgreSQL release qualification

**Status:** PG-6.2/3 operating checks pass on the current candidate. PG-6.4 is
open after a failed 1,000-run query probe; the proposed storage change awaits explicit
approval. PG-6.1 is implemented. All functional gates have passed across
development candidates; the final same-candidate rerun is deferred to PG-6.5 at
the user's request to move on. PG-6.1 is not a completed single-candidate release
qualification.
PG-6 remains open until all five checkpoints below pass. PG-5 is closed under the
[fresh-database scope decision](pg5-migration-rehearsal.md); legacy test-data
transfer is not a prerequisite.

## Checkpoints

| Checkpoint | Acceptance |
| --- | --- |
| PG-6.1 — Functional release | One source fingerprint across engine/SDK, effects, outbox, remote host, coding product, embedded consumers and dashboard; packaged SQL releases and browser flows; successful disposable database cleanup. |
| PG-6.2 — Backup and restore | Logical and physical backup/restore plus point-in-time recovery on persistent storage; verify engine and host evidence, restart/replay behavior and measured recovery times. |
| PG-6.3 — Operating failures | Persistent-media primary interruption, connection exhaustion, pool recovery, lock/deadlock and ambiguous-commit drills; verify ownership, bounded failure and receipt recovery. |
| PG-6.4 — Workload tiers | Fixed 1k/10k/100k retained-run tiers and 60-minute load/soak gates against the existing budgets; report latency, resource use and storage growth. |
| PG-6.5 — Final candidate | Rerun all gates on one unchanged candidate; publish operating/restore runbooks, measured resource envelope and known limits. |

PG-7 then switches the selected preview to a fresh PostgreSQL database. PG-8 removes
Mnesia runtime modules and dependencies and repeats final release qualification.

## Functional release runner

```sh
CHROMIUM_PATH=/path/to/chrome \
python3 scripts/check_postgres_release.py --output /tmp/loom-pg6-release-check
```

Use a new output directory. The normal Erlang/Elixir, C, Python, Node/Playwright,
Docker Compose and OpenSSL toolchain is required; dependency resolution needs the
local cache or network. `CHROMIUM_PATH` is optional when Playwright's matching
browser is installed. The runner retains a root JSON report and logs, seven child
reports and their logs, browser screenshots and coding inspection artifacts.

The runner first checks architecture, whitespace, a fresh native build/xref,
protocol/supervision tests, formatting and dashboard components. It then runs these database-owning gates
sequentially to avoid shared build-directory races:

| Gate | Coverage |
| --- | --- |
| Engine | Foundation, store conformance, native PostgreSQL parity, SDK, cold recovery, payload/storage bounds and transaction uncertainty. |
| Effects | SQL host mutations and receipts, rollback and cancellation fences. |
| Outbox | Claims, attempt limits, receiver identity and restart recovery. |
| Remote host | Public SDK transport and independent sender/receiver recovery. |
| Coding | Full coding suite on SQL; killed-VM recovery; fresh inspection consumer with deterministic Codex/Claude/OpenCode fixtures; packaged release create/reopen, signed approval replay and local Git result. |
| Embedded | Two-instance SQL host and fresh path/Git package consumers with release restarts. |
| Dashboard | SQL lifecycle/effect/retry/repair recovery, release boot, browser interactions, fresh pinned-Git package and host/retention suites. |

Every child must pass on the root source fingerprint and record successful
database cleanup. The final digest must still match; source edits during the run
invalidate the qualification. Markdown documentation is excluded from that digest.
SIGTERM/interrupt handling records failure and invokes owned-resource cleanup.

Coding tests select SQL explicitly through the qualification harness. Its four
isolated databases separate the suite, crash fixture, inspection consumer and
release recovery. Runtime roles execute workflows; migration credentials are used
only for explicit schema setup. The crash fixture waits for startup recovery to
suspend uncertain work before checking that the retained side effect happened once.
Two packaged coding VMs verify completed state and exact approval replay.

The fresh dashboard package consumer fetches an exact local Git snapshot, removes
the original source and asset-build directories, and serves packaged assets from
its SQL release. It checks the actual PostgreSQL store and that Mnesia is stopped.
Coding and embedded release fixtures also assert SQL operation with Mnesia stopped.

## Evidence boundary

PG-6.1 uses disposable tmpfs PostgreSQL containers and deterministic local workers.
Component rendering may use explicit ETS fixtures. The inherited native parity
matrix retains explicit legacy crash/import and direct ETS projection fixtures;
its recorded SQL instance count distinguishes SQL execution from a mixed test count.
Mnesia remains packaged until PG-8; stopped-Mnesia SQL execution does not claim dependency removal. Existing
outage checks are functional evidence, not persistent-media operational qualification.
Backup/PITR, sustained workload results and production recovery-time claims belong
to the remaining checkpoints. No live preview changes or paid provider calls run.

Development checks passed the SQL coding gate and an interrupted-run cleanup
probe. An initial consolidated run was deliberately interrupted to add native
protocol/supervision coverage; its database cleanup passed. The first dashboard attempt stopped because Playwright's default browser
was absent; the consolidated run uses the installed Chromium explicitly. The
second consolidated attempt passed six gates and browser checks, then exposed a
fresh-package readiness race: HTTP could respond before backend verification. The
package gate now waits for both HTTP and its SQL verification marker. The final
candidate result will be recorded in [validation history](validation.md).

The third consolidated attempt passed browser/package checks and 137 of 138 host
tests, then failed a single-flight assertion because a blocking test worker expired
its five-second fixture timer during SQL-backed UI interactions. The five related
host fixtures now wait for explicit release or test-owner death. Actual ExUnit and
qualification timeouts are unchanged; no workload threshold was relaxed. A targeted
SQL rerun held the worker for 5.5 seconds before continuing UI assertions and passed
authority/single-flight checks, with database cleanup (`/tmp/loom-pg6-worker-check.log`).

## Earlier checkpoint — 2026-09-24

The user asked to stop the extended repeat qualification and move on. The final
candidate dashboard gate passed in `/tmp/loom-pg6-release-4/dashboard/report.json`,
including the corrected blocking fixtures, browser, fresh package consumer,
host/retention suites and cleanup. Build/xref, protocol/supervision, formatting,
architecture and component checks also passed on that candidate.

Engine/SDK, effects, outbox, remote, coding and embedded gates passed in
`/tmp/loom-pg6-release-2/` before the later test-fixture fixes. Their results remain
valid development evidence, but do not prove a final shared source fingerprint.
The fourth consolidated run was deliberately interrupted during the engine rerun;
its failed/interrupted report is retained, not relabeled as passed. Finish the
single-candidate matrix in PG-6.5. Next implementation checkpoint is PG-6.2
backup/restore. No live preview or runtime defaults were changed.


## Current remaining-work checkpoint — 2026-09-24

The user authorized completing all remaining PG-6 checkpoints together. The new
persistent-media operating runner is `scripts/check_postgres_operations.py`;
[the operating runbook](postgres-operations.md) describes its scope and recovery
procedure. Development evidence in `/tmp/loom-pg6-operations-dev-4/report.json`
passed logical backup/restore, verified physical backup/restore, deliberate backup
corruption rejection, point-in-time recovery, repeated host reopen/replay, persistent
store/engine transaction failures, pool and lock exhaustion, and primary SIGKILL
recovery. The targeted `/tmp/loom-pg6-pool-dev-2/report.json` also passed actual
PostgreSQL runtime-connection exhaustion with reserved administrative access and
subsequent runtime recovery. These precede the final consolidated candidate run.

`scripts/check_postgres_load.py` and its fixtures are a development harness, not a
completed PG-6.4 runner. It uses persistent storage, real SDK submissions, 2 KiB
input/output payloads, model attribution, browser viewers and measured pool checkout,
query/completion latency, resource use and WAL growth. Its report explicitly sets
`qualification: false` and lists missing acceptance evidence. For a diagnostic run:

```sh
CHROMIUM_PATH=/path/to/chrome \
python3 scripts/check_postgres_load.py --output /tmp/loom-pg6-load-probe \
  --runs 1000 --viewers 0 --seconds 20 --probe
```

The first 1,000-run probe failed the fixed list and history latency gates (4,108 ms
and 2,093 ms p95 respectively). Completed workflows, exact scoped totals and zero
verified cost reconciled. Batched scope validation removed per-workflow SQL
rechecks; the following session-setting batching change passed exhaustion/recovery
checks but has not yet been measured in that profile. Failed development reports
remain failed; no 60-minute tier has been qualified.

The proposed compact-read fix requires additive schema 9. Automatic approval review
rejected applying that schema/storage-path change pending explicit user approval.
[The concrete proposal](pg6-query-projection-proposal.md) records the measured
problem, changed columns and read paths, compatibility risks and required tests.
Schema 9 has **not** been applied. PG-6 remains open: finish the query/load work and
run all operating, workload and functional gates on one unchanged fingerprint.
PG-7 preview cutover and PG-8 Mnesia removal remain separate.


The refreshed complete operating run passed on source fingerprint
`8a066b1447daac4c0095e698bf8f77de43e86824f68d397f0599696cacb38a7f`:
`/tmp/loom-pg6-operations-dev-5/report.json`. All nine scenarios and owned-resource
cleanup passed, including the batched scope/session-setting changes and actual
server connection exhaustion. Logical restore plus two host reopens took 3.054 s,
physical restore plus two reopens 2.746 s, PITR plus two reopens 2.863 s, and primary
restart plus host verification 1.584 s. These timings cover the small correctness
fixture, not the retained-history tiers or a production recovery commitment.
PG-6.2/3 implementation and their current-candidate checks are complete; the final
shared-candidate matrix still depends on PG-6.4 and the pending query change.
