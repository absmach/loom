# PG-3 authorization and transaction retries

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../README.md) and
> [current status and roadmap](../internal/roadmap.md). Original evidence and limits remain below.

**Historical slice record.** The later [PG-3 qualification](pg3-qualification.md)
consolidates the final acceptance, schema 7, transaction/error audit and evidence.
Remaining-gate statements below describe this slice's original checkpoint.

This slice moves the remaining budget, outstanding-capacity and schedule command
policy checks out of PostgreSQL transactions. **PG-3 remains in progress.** The
full failure audit, fresh-VM workflow recovery and accepted-payload qualification
are separate remaining gates in the [transition plan](design/postgresql-transition.md).

## Command ordering

The internal `loom_store:authorized_transaction/4` primitive takes three callbacks:
a database-only snapshot, host authorization, and a database-only commit using
that snapshot. PostgreSQL executes them in this order:

1. Borrow one connection and acquire the existing per-instance writer admission
   lock, before beginning a SQL transaction.
2. Read the snapshot in a fenced read-only transaction and finish that transaction.
3. Run authorization once, outside SQL, while retaining writer admission.
4. If allowed, run the commit callback in a fenced SERIALIZABLE transaction.
   Confirmed serialization/deadlock rollbacks may repeat this database-only body;
   they do not repeat the policy callback or release writer admission.
5. Release writer admission and return/reset the connection on every exit path.

This ordering preserves revocation after waiting behind an admission or another
writer. Receipt replay still requires current authorization. The existing early
budget/capacity check remains, so a successful command can perform that early
check and one final check; SQL retries do not multiply either check. Schedule
commands use one final check. The snapshot remains stable against cooperating
instance writers while policy runs. Direct maintenance writes require a stopped
instance, as before. Ownership is checked again before writes and before COMMIT;
the admission lock itself grants no authority.

Denied commands do not enter the write callback. Policy exceptions release the
connection and lock; the host authorization boundary continues to map policy
exceptions to `forbidden`. A lost COMMIT acknowledgement is still
`commit_unknown`, with no automatic replay of the write or policy. Commands and
receipts retain their existing identities and wire formats. SQL schema remains 6.

Policy callbacks must remain prompt and non-reentrant. An attempted store call
from the authorization phase fails explicitly instead of borrowing a second
connection or waiting on its own writer lock. The existing transaction deadline
covers admission, snapshot, authorization and commit. A slow policy can exhaust
that deadline; it cannot extend the subsequent write's deadline. The pool's
borrower watchdog also releases the SQL session if the borrower dies or stalls.
This does not forcibly terminate arbitrary host callback code.

`loom_authorization:check/4` now rejects invocation from an active PostgreSQL
transaction. This catches indirect regressions before calling host policy. It is
an internal programming error, not a database outage or an implicit grant.

The temporary Mnesia/ETS implementations retain their prior lock-and-authorize
transaction behavior. This slice does not certify Mnesia callbacks as retry-free,
introduce permanent dual-backend support, or change the live preview's backend.

## Audit boundaries

The reviewed native paths include submission, workflow commands, admission,
continuation/retry, reconciliation, usage corrections, bulk operations and scoped
queries. Dispatch, adapter loading, policy callbacks, worker starts and status
messages occur outside the reviewed database-only callbacks. The executable
policy guard also runs throughout the PostgreSQL native/SDK parity profile.
This is not proof of every host callback or every failure interleaving; the
remaining PG-3 failure and fresh-VM gates stay open.

## How to test

```sh
python3 scripts/check_postgres_engine.py --output /tmp/loom-pg3-authorization-check
```

Use a fresh output directory and the existing pinned Docker/PostgreSQL and
Erlang/Elixir prerequisites. The runner uses disposable databases and makes no
model calls or live-preview changes.

The store profile proves a real serialization conflict repeats only the write
body, plus deterministic snapshot serialization and write deadlock retries with
exactly one policy call. It checks denial, exception cleanup, forbidden nesting,
reentry rejection and a deliberately lost COMMIT reply with one policy invocation
and a retained receipt. Native controls retain the tests that revoke permissions
while commands wait for the store, as well as denied receipt replay, stale
revisions and command identity conflicts. An engine test checks the policy guard.

## Database qualification

`/tmp/loom-pg3-auth-1/report.json` passed on source fingerprint
`e990d1df34f16c02cd94670a7e1df784bc093736069ec16d7b1167fb74afc188`.
Foundation, store and engine fault checks passed, including one deliberately lost
COMMIT reply. Native parity passed 176 tests with 170 PostgreSQL instance starts;
all 39 SDK tests passed. Explicit Mnesia and direct ETS fixtures retain their
original backend. These are not fresh-VM full-workflow or PostgreSQL dashboard
release results.

The same source passed all 29 existing release stages in
`/tmp/loom-pg3-auth-release/report.json`, including 577 suite tests, fresh package
consumers, recovery/restore and browser validation (90.13 seconds).
`/tmp/loom-pg3-auth-results.json` joins the source-matched reports. Full details
are in the [validation history](validation.md).
