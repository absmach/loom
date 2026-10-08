# Atomic production acceptance

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Production activation is an operator decision backed by a retained evidence
package. It is separate from retiring the legacy scheduler. A first bounded
cohort cannot be required to have already completed its own production drain.

The acceptance checker validates the existing integration and release reports,
then an optional reviewed package. The package binds the Atomic source, Loom
source, dependency pins, immutable application image and runtime deployment.
Recorded parity is recomputed from the corpus and observations; cleanup and
accounting require provider evidence. Every external report has a retained,
hash-bound review. Hashes establish integrity, not authenticity: the release
operator must verify provenance and deployment identity before registering the
result through the trusted release API. No product endpoint can register it.

Acceptance records and revocations are append-only. An acceptance has an expiry,
profile, workflow version, explicit accounts and a lifetime admission budget.
Production activation requires the configured deployment identity to match the
accepted identity. Every new admission rechecks identity, expiry, revocation and
the budget under the same database lock as cohort updates. Re-enabling a cohort
does not reset the budget. Accepted jobs, bindings and commands retain their
owners through rollback, revocation, expiry and configuration changes.

Monitoring reports the acceptance status, consumed admissions and existing drain
obligations. Routing rollback remains available even when acceptance fails.
Neither a clear local drain nor a validated activation package authorizes legacy
deletion. Legacy cleanup receipts, Atomic-owned work and production
drain need their own review after admissions are quiesced.

Live qualification requires a reviewed sanitized corpus, an explicitly selected
runtime environment, actual provider receipts and cohort account identifiers.
Unit fixtures and isolated recovery drills exercise the controls but cannot
satisfy those external gates. No production cohort is enabled by the tests.

## Evidence package

Run the updated baseline first, on one unchanged candidate:

```sh
python3 scripts/check_atomic_shadow.py --cohort --recovery --acceptance --precommit \
  --output /tmp/atomic-acceptance-integration-new
python3 scripts/check_atomic_release.py --output /tmp/atomic-acceptance-release-new
python3 scripts/check_atomic_parity.py /reviewed/corpus/manifest.json \
  --require-recorded --output /reviewed/parity-new
```

The integration runner owns and removes its disposable databases. Its acceptance
drill uses deliberately fabricated attestations and four fresh Atomic VMs. Two
independent connections compete for one remaining admission. Later VMs revoke
the acceptance, roll back routing and retry a reformatted report. None of these
fixtures qualifies a real deployment or provider.

The optional package is a JSON object with `schema_version: 1` and these fields:

| Field | Contract |
| --- | --- |
| `identity.atomic_source_sha256`, `identity.loom_source_sha256` | Exact qualified source digests, 64 lowercase hex characters |
| `identity.dependency_pins` | Exactly `loom_client`, `loom_airlock`, `airlock`, each a full Git revision |
| `identity.image_id` | Exact qualified application image, `sha256:` plus 64 hex characters |
| `identity.deployment_id` | Deployment identity verified by the operator |
| `identity.runtime` | Exactly `provider`, `cluster`, `namespace`, `runtime_class`, `image_id`; the runtime image must also be immutable |
| `accounts` | 1–1000 distinct canonical account UUIDs; an activation may select a subset |
| `profile`, `workflow_version` | Immutable service profile and workflow version `"2"` |
| `max_jobs` | 1–10000 total admissions across all cohort revisions using this acceptance |
| `expires_at` | UTC timestamp, in the future and at most seven days away |
| `gates` | Exactly `real_history_parity`, `real_provider_cleanup`, `real_provider_cost` |

Each gate has `report` and `review` artifact references. A reference is an object
containing `path`, `size_bytes` and `sha256`. Paths are canonical and relative to
the package directory; symlinks and traversal are rejected. Each file is limited
to 64 MiB and the package to 256 MiB. JSON duplicate keys are rejected.

Every review contains `schema_version: 1`, `decision: "accepted"`, its gate name
in `gate`, the exact `report_sha256`, the full `identity`, `reviewer`,
`provenance_ref` and UTC `reviewed_at`. Reviews must be at most seven days old.
The provenance reference identifies the independently checked capture/provider
record. The reviewer must inspect the report's transitive artifacts, not just its
summary. These are retained attestations, not cryptographic signatures or a
replacement for operator authentication.

### Recorded parity

The parity entry additionally has `corpus` and `observations` references. Retain
the corpus directory with its artifact paths intact. The checker loads all
recordings, requires recorded coverage of every scenario and recomputes the
comparison, including the recorded legacy oracle. It checks exact case results,
source digests and dependency pins against the baseline. A synthetic corpus,
partial coverage, changed observations, local dependency override or common
wrong answer cannot qualify merely because a review says it passed.

### Provider cleanup

The cleanup report contains `result: "passed"`, the full `identity`, UTC
`observed_at`, `provenance: "provider_observation"`, `fresh_vm_receipt: true`,
and a `scenarios` object. Every scenario has `result: "passed"`, `session_id`
and an `evidence` artifact reference:

| Scenario | Required normalized observation |
| --- | --- |
| `paused_writer` | Authoritative stopped receipt after stopping a paused writer |
| `interrupted_provisioning` | Creation fenced and stop established despite interrupted admission |
| `lost_stop_reply` | Stop established despite losing its original reply |
| `restart_receipt` | The same durable stop evidence recovered after observer restart |
| `repeat_creation_refused` | Provider refuses reuse of the retired session identity |
| `missing_is_unknown` | A missing, unobserved session remains unknown |

Each normalized observation contains the matching `session_id` and exact
`runtime`. Stop observations require `state: "stopped"`, `creation_fenced: true`
and a `provider_receipt` reference. The last two scenarios require
`state: "creation_refused"` and `state: "unknown"`, respectively. Provider
receipts and the scenario assertions need provenance review; the checker does
not authenticate Kubernetes records or itself inject these faults.

The existing `scripts/qualification/kubernetes_cleanup.exs` probe covers the
paused-writer, restart, repeat-creation and unknown-session observations. Its
output alone does **not** cover interrupted provisioning and lost-stop-reply
qualification. Retain those additional target-runtime observations and review
their authoritative receipt origins before assembling this report. A 404, delete
acknowledgment, expired lease or dead worker is not a stopped receipt.

### Provider accounting

The accounting report contains `result: "passed"`, the full `identity`, UTC
`observed_at`, `provenance: "provider_receipts"`, `fresh_vm_settlement: true`,
`held_reservations: 0`, `pricing_caught_up: true`, and a nonempty `calls` array.
Provider observations must predate their review and be at most seven days old.

Each unique `call_id` has `scenarios`, `receipt`, `pricing_revision`, `currency`,
`gateway_usage`, `gateway_cost`, `billed_credits`, `expected_credits`,
`credits_released: true` and `settlement_count: 1`. Costs and credits are bounded
nonnegative decimal strings; usage is a nonempty map of nonnegative integer
quantities. The normalized receipt contains the matching `call_id`, `runtime`,
`currency`, `usage`, `cost`, `provenance: "actual_provider"` and `provider_receipt`.
The checker compares quantities and cost exactly, and billed credits against the
reviewed expected credits. The reviewer independently verifies the pinned pricing
revision and expected charge calculation against the actual retained ledger.

The calls must collectively cover `late_receipt`, `restart`, `duplicate_receipt`
and `no_start_zero`, with at least one nonzero provider charge. A no-start record
uses `provenance: "durable_no_start"`; usage, cost and billed credits must all be
zero. It cannot substitute for the paid provider records. Duplicate settlement,
unreleased credits and quantity/cost differences block activation.

```sh
python3 scripts/check_atomic_acceptance.py \
  --integration /tmp/atomic-acceptance-integration-new/report.json \
  --release /tmp/atomic-acceptance-release-new/report.json \
  --package /reviewed/activation-package.json \
  --require-activation-ready --output /reviewed/acceptance.json
```

`--require-cutover-ready` is an alias for the activation-readiness check. The
report still says `production_cutover: false`: validation did not activate
anything. `legacy_callers` and `production_drain` remain independent blockers to
retirement, and `legacy_retirement_ready` remains false.

## Register, activate, observe and roll back

Deploy the tested image and configure `Atomic.Orchestration.Loom` with
`mode: :production` and `deployment_identity: identity`, using the exact
string-keyed identity object above. This joins the existing service credential
resolver, workers and relay configuration; it does not configure them for you.
All nodes accepting requests must use the same reviewed identity. The operator
must verify it against the actual deployment rather than copying it blindly from
the evidence. This configuration is trusted deployment metadata, not runtime
image discovery. Changing a profile must never retarget an accepted binding.

Use a trusted release session after inspecting the package and intended accounts:

```elixir
{:ok, acceptance} = Atomic.Release.accept_loom_evidence(
  File.read!("/reviewed/acceptance.json"), "operator-identity", "review reference")

# Read the current revision and use it in this compare-and-set operation.
Atomic.Release.loom_cohort()
Atomic.Release.configure_loom_cohort(expected_revision, %{
  enabled: true, acceptance_id: acceptance.id, accounts: reviewed_accounts,
  profile: reviewed_profile, workflow_version: "2",
  operator: "operator-identity", reason: "bounded cohort activation"
})

Atomic.Release.loom_monitor()
Atomic.Release.loom_drain(reviewed_accounts)
Atomic.Release.rollback_loom_cohort(current_revision, "operator-identity", "stop new routing")
Atomic.Release.revoke_loom_acceptance(acceptance.id, "operator-identity", "evidence disputed")
```

These release functions start the repository without starting workers. Acceptance
registration is idempotent by package digest, so JSON formatting changes cannot
create a new budget or undo revocation. Conflicting policy under the same package
digest is rejected. Registering a genuinely new reviewed package is a new operator
decision and creates a separate budget. Registration itself never enables routing.

Production admissions take an exclusive transaction advisory lock through the
job, binding, command and immutable budget receipt commit. Isolated admissions
retain the shared lock. Activation, rollback and revocation take the exclusive
lock, making them ordered against acceptance. All budget receipts are retained,
including for failed or cancelled jobs. Duplicate requests return their original
job before consuming another admission.

After expiry, revocation, exhausted budget or identity mismatch, new requests use
the existing Atomic route. Previously accepted Loom requests retain their owner,
profile, command and worker path. Keep Loom workers, relay, provider cleanup and
billing recovery running after rollback. A disabled cohort retains the account
list and acceptance identifier for monitoring. Monitor reports are observations,
not a global consistent snapshot or authorization to retire services.

## Legacy boundary and outstanding live work

The production source audit now finds one legacy lease-acquisition entry point:
`Orchestration.Execution`, for Atomic-owned jobs. The unused synchronous
`Versions.restore/3` helper is removed; callers use `Versions.Restores.request/3`.
Restored preview reconnect reads immutable version source into a separate session
workspace, without mutating the generation directory or acquiring a legacy lease.
It waits for writer retirement and serializes preview retirement against session
lending. See the updated [caller audit](s7c-readiness.md#caller-audit-and-deletion-boundary).

The existing dispatcher, reconciler, leases and workers remain during the bounded
cohort. Removing them still requires production drain evidence; activation does
not silently authorize deletion. The compatibility code migration is complete,
so no further preview/cache framework is a prerequisite for the live rollout.

To finish live acceptance, supply the reviewed complete recording corpus,
authorized target runtime, real provider usage/cleanup evidence and cohort
account list. No such target or real evidence is selected by the local runner.
