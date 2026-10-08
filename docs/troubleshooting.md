# Troubleshooting

Start with the host's current revision, the affected instance/scope/workflow ID,
its latest snapshot and a sanitized error. Avoid printing environment dumps,
connection maps, raw provider output or receipt keys. Use the smallest reproduction
that exercises the failure; a full release qualification is not the first step.

## Setup and startup

| Symptom | Check and action |
| --- | --- |
| `rebar3 release` / `escriptize` produces no Loom client | Those belonged to the removed standalone application. Use the [current quickstart](getting-started.md) or build your host with Mix. |
| Missing sibling dependency | Keep the full repository checkout; SDK/dashboard/code packages depend on `apps/` and sibling packages. For Git dependencies use a pinned `subdir`. |
| Missing OTP `json` | Use OTP 27+; the recorded development environment uses OTP 29. |
| `explicit_storage_required` / invalid instance options | Supply `storage: {:postgres, pool}` or explicit test-only `:ets`; Mnesia is not selectable. |
| Missing database environment in dashboard host | Start through the preview launcher or supply the host's required PostgreSQL/secret-file settings. The host has no durable fallback. |
| `invalid_postgres_config` | Check required keys, numeric bounds and TLS settings. Plaintext `:local` accepts only literal loopback addresses, not `localhost`. |
| Schema mismatch or missing tables | Use migration credentials for explicit core migration/runtime grants, plus host business migrations. Runtime credentials cannot repair schema. |
| Pool or instance ownership lost | Inspect PostgreSQL availability and the original host. For the default fail-stop host, restore connectivity and explicitly restart. For opt-in HA, follow the [ownership/fencing protocol](high-availability.md); never start an independent replacement owner. |
| Preview initialization says already initialized | Reuse `start`/`status` for that state directory. Use a different empty directory for a new preview. |
| Preview rejects filesystem | Choose persistent disk-backed state; the helper rejects tmpfs, ramfs and overlay. |
| Receipt key/identity mismatch | Restore the original private key and matching manifest from the same deployment. Do not replace them with freshly generated authority. |
| Address already in use | Choose another preview HTTP `--port`; do not stop an unrelated listener. Database and HTTP ports are separate. |

For the tutorial's database status, from the repository root:

```sh
python3 scripts/preview_postgres.py status \
  --state "$PWD/examples/dashboard_host/data/tutorial"
```

The preview launcher's managed environment deliberately strips inherited Loom
variables. Use [host configuration](configuration.md#dashboard-example-environment)
for intentional custom settings. `prepare` is the explicit setup command;
`run` does not migrate or seed automatically.

## Workflow and command failures

| Symptom | Meaning and next step |
| --- | --- |
| `forbidden` or a hidden run | Recheck authenticated context and current host policy. Scope/actor fields alone do not grant access. |
| `stale_revision` | Read a new authorized snapshot and review it before constructing a new command. |
| Conflicting command replay | Preserve the original command ID and exact payload. A different request needs a separate intentional identity. |
| `unavailable`, timeout or `durability: :unknown` | A command may have committed. Recover the host/database and inspect or replay the existing receipt. |
| Active but not executing | Inspect dependencies, local capacity, admission/budget reservations and current operation authorization. |
| Suspended after restart/failure | External work may have happened. Inspect the attempt and existing evidence; do not blindly retry. |
| Approval rejected | Confirm the gate is waiting and the host receipt binds its candidate/evidence/policy/revision and current actor. |
| Retry unavailable | Retry requires the exact eligible attempt, verified retry-safe evidence and remaining limits. Suspended alone is insufficient. |
| Reservation remains held | Missing/unknown settlement is not zero usage. Recover host-verified evidence before clearing accounting. |

See [recovery](operations.md#recovering-interrupted-work) for the complete sequence.
A successful inspection does not resume a workflow automatically. A cancellation
acknowledgement is separate from proof that the effect can no longer commit.

## Dashboard

Missing rows usually warrant checking scope/workspace, UTC creation range, search,
status filters and authorization. The initial 24-hour range is fixed while polling;
use **Latest 24 hours** to move it forward. Narrow oversized cohorts rather than
assuming partial totals are correct.

If a LiveView does not connect, check the host's `/live` socket, signed session,
CSRF setup and packaged JavaScript hooks. Missing styling usually means the
`/loom-assets` static mount or versioned stylesheet is absent. Follow all asset
steps in the [dashboard integration guide](../packages/loom_dashboard/README.md).

Revoked access clears data on refresh. An event-history expiry notice means the
cursor predates retained events; recover from a fresh snapshot. It does not mean
command receipts or the run were deleted. An unavailable artifact belongs to the
host's artifact storage/download policy.

## Coding agents and repositories

Check that the configured executable exists in the host process environment and
is authenticated. Use the installed CLI's compatible profile; the repository's
provider fixtures do not guarantee every future version's wire format.

`invalid_agent_response` means the final response did not satisfy the stage's JSON
contract. `incomplete_agent_response` means the stream lacked required completion
evidence. Earlier valid-looking output does not override a later failure. Check the
[agent contract](coding-workflows.md#agent-adapters) and sanitized process reason/exit status.

A timeout or output-limit failure can follow worktree changes or charges. Preserve
the worktree and inspect the exact attempt before another invocation. The process
guard must compile successfully; there is no unguarded execution fallback.

If candidate creation or publication fails, check the configured base ref, Git
identity, worktree state and existing `loom-code/<workflow-id>` ref. Do not delete
unrelated branches/worktrees or change a retained candidate just to bypass the
check. A completed coding workflow publishes a local branch; it does not push,
merge `main` or create a pull request.

## Reporting a reproducible issue

Include the commit, toolchain versions, backend/schema version, affected public
API/action, expected versus observed result and a sanitized error/receipt identity.
Describe whether a restart, response loss or permission change preceded it. Provide
a deterministic small fixture where possible. Keep secrets, private source and raw
provider transcripts out of reports. Developers can select a focused runner from
[Testing](internal/testing.md) rather than starting the entire matrix.
