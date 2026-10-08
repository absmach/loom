# AF1 authoring contract and baseline

> Historical record. This describes an earlier design or qualification checkpoint,
> not the current setup or release scope. See the [current guides](../../README.md) and
> [current status and roadmap](../../internal/roadmap.md). Original evidence and limits remain below.

Date: 2026-10-08. Before implementation: `4441428`.
Scope: A0–A3, Loom repository only. A4–A6 and full W19 acceptance remain separate.

## A0 audit and decisions

The existing SDK already builds native definitions and validates graph semantics.
The authenticated service accepts trusted registered workflow names/versions, not
executable source. Independent client workers already own durable journals, receipt
inspection and delivery replay. Existing tutorials need embedded-host knowledge;
they do not offer a consumer scaffold, machine-readable authoring diagnostics,
operation contracts or a scriptable development cycle.

AF1 chooses **fixed-v1 JSON** as the portable source representation. Structural
schemas and decoding share native descriptors. The existing native definition
validator is the semantic authority; the tool does not implement scheduling.
The native SDK keeps its loop/wait/child support; fixed-v1 reports these as unsupported.
JSON Pointer source locations are exact within the supplied document; AF1 does not
claim editor line/column mapping. Canonical serialization uses native-v1 sorted
UTF-8 keys, not JCS. Workflow content digests remain the existing native digests.

Ownership: `loom_elixir` exposes `Loom.Authoring`; `loom_server` provides authorized
catalogue/validation adapters; `loom_client` supplies independent HTTP methods;
`loom_authoring` owns Mix development commands and the SDK fixture runner. The
Python launcher only forwards commands and separates build logs from JSON. The
independent `authoring_worker` example contains deterministic operation source and
public contracts. Neither it nor the sample worker imports the engine.

Operation input/output descriptions use a bounded JSON Schema subset: type,
properties, required, additionalProperties, items, enum, minLength, maxLength,
minimum, maximum, maxItems. Unrecognized schema keywords fail host initialization.
Input schemas describe **step input**, not the whole execution envelope. They are
additional development diagnostics, not a new runtime enforcement contract. Outputs
are checked by deterministic fixtures. Workflow input and dependency compatibility
remain operation responsibilities. Missing metadata stays absent, never inferred.

Catalogue visibility needs native `observe_authoring`, per-operation
`observe_operation`, and per-workflow `observe_workflow_definition` permissions.
Service workflow visibility is also intersected with the credential allowlist.
Discovery shows effect, dispatch and reservation from the actual instance registry;
only explicitly published description/input/output metadata is added. Module,
options, credentials and gate-policy implementation never appear. Cursors bind
filtered content and credential context and expire when either changes. Validation
never establishes execution permission. Submit/execute/gate/completion checks remain
unchanged. Unknown and invisible operations share one unavailable diagnostic.

Development registration writes canonical JSON to a trusted host directory, with
exclusive name/version identity and conflict rejection. The host reads it at
startup. It does not compile source, upload code or grant authority. Changed worker
code requires reviewed worker packaging and a new operation version. Retained runs
keep their existing native frozen definitions. AF1 is not an artifact promotion service.

## Before/after coverage

| Requirement | Baseline at 4441428 | AF1 acceptance |
| --- | --- | --- |
| AF-01 entry/discovery | Multiple SDK/API references; no common authoring entry | One guide, schema and bounded scoped catalogue |
| AF-02 composition | Native builders and fixed fixtures | Coding/document scaffolds; dependencies, parallel branch and gate |
| AF-03 diagnostics | Native errors, some graph reasons opaque over HTTP | Stable codes and zero-based JSON Pointer paths |
| AF-04 fixtures | Contributor/host-specific test setup | Fresh consumer directory → deterministic public SDK test |
| AF-05 tools | HTTP client, no dev command cycle | discover/scaffold/validate/test/register/run/inspect; full MCP later |
| AF-06 evolution | Immutable definitions in existing runs | canonical diff, version conflict guard, new-version registration |
| AF-07 recovery | Worker journal/recovery contracts | Existing failure fixtures rerun; receipt-only recovery, unknown stays unknown |
| AF-08 authority | Native policy + service roles | Catalogue and validation denial tests; no source upload |
| AF-09 measurement | No standalone agent authoring evaluation harness | Deterministic development baseline recorded; model evaluation unsupported below |
| AF-10 compatibility | Elixir 1.17+/OTP 27+, service v1 | Same minimum; fixed-v1 capabilities and explicit unsupported kinds |

## Frozen deterministic acceptance protocol

Recorded before running the retained acceptance runner. Profile `af1-development-v1`:
one coding and one non-coding consumer; no providers; owned local Compose stack;
clean temporary source directories; exact template bytes retained by source digest.
E1: document scaffold, validation and fixture test, gate blocks downstream publication.
E2: coding scaffold, deliberately failing candidate, diagnostic, one source repair.
E3: invalid dependency repaired once; unsupported kind, unavailable operation, wrong
version and input mismatch are rejected. HTTP tests additionally cover denied scope.
E4: duplicate submission and completion evidence plus service/worker restart; existing
worker journal tests cover crash-after-effect and explicit inspection of uncertainty.

Required deterministic completion: 100% of declared cases, zero unexpected
publication before approval, zero private engine calls by consumers, zero
unauthorized effects. At most one deliberate source repair per E2/E3. Per CLI command
budget: 30 seconds after dependencies are built; complete isolated Compose journey:
180 seconds excluding image builds/startup. These generous limits catch hung tools;
they are not service performance or model-quality claims. Keep every failed runner
report and its reason. Successful checks may not overwrite failed directories.

**Model-based baseline:** unsupported in this environment as a reproducible benchmark.
No independently instrumented agent-client runner or model usage/context trace is
configured. The implementation conversation is developer-assisted work, not a blind
E1–E4 authoring trial. Completion rates, context/tool-call/repair/elapsed budgets for
model trials and provider/model version manifests therefore remain unmeasured; do
not substitute deterministic test times. A4/A6 must set those thresholds before
model acceptance runs and qualify two independent agent-client integrations. No
model-based AF-09 or whole-W19 completion claim follows from AF1 tooling delivery.
