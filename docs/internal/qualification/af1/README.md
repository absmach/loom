# AF1 deterministic qualification

Date: 2026-10-08. Base revision: `4441428bb7843a39617fe6614817d5e368ace6ed` plus the implementation working tree.
The [final report](report.json) records source fingerprint `b0e684dd69a538e90ad235a32f3be5e3768a3c711ee850f7719e1a8e3c826466`,
Elixir/OTP/Python versions, exact host/worker image IDs, every command result and timing.

**Passed:** E1 document composition and gated fixture publication; E2 coding failure
and source repair; E3 invalid dependency, unsupported feature, unavailable operation,
incompatible operation version and input mismatch; E4 submission replay, retained
receipt inspection, worker recovery contracts and durable host/worker restart.

The final runner passed 31 targeted tests (5 SDK, 19 HTTP/recovery, 5 development,
2 independent-worker), with 6 configured PostgreSQL/S6-specific exclusions from the
existing fleet suite. Separate acceptance exercised the new path on PostgreSQL with
verified TLS, an independent released worker and a released API/dashboard host.
It completed both authored workflows, blocked publication before a trusted approval,
replayed the identical submissions and approval, and preserved all six receipts across
host/worker restart. Remote journey: 18.783 seconds; complete
runner including contract checks and startup: 80.675 seconds. Owned
Compose containers/volume and temporary credentials were cleaned up successfully.
The user's existing local stack and other repositories were not modified.

[Additional focused checks](additional-checks.json): 13 native protocol tests,
6 independent-client tests, 5 pure host credential/registration tests, and 3 Compose
credential-initialization tests passed. Generated schema conformance covered two
valid templates and ten invalid structural variants. OpenAPI freshness, architecture
boundaries, source formatting and whitespace checks passed.

## Retained attempts and evidence limits

- [Initial harness failure](initial-harness-failure.json): Compose configuration export omitted the setup profile, so `migrate` was absent. No workflow executed; owned-resource cleanup passed. The runner now exports the setup profile.
- [First complete pass](before-json-hardening.json): verified the development and durable execution loop before the final JSON-boundary regressions were added.
- [JSON-hardened pass](before-fixture-null-fix.json): passed the same-source runner before the fixture's JSON-null parity correction.
- [Final pass](report.json): includes single-decode validation, bounded traversal, structured compile errors, complete attempt identities and local/remote JSON-null parity.

The source fingerprint covers repository apps, packages, examples, scripts, Docker
configuration and the frozen authoring contract. Documentation/evidence updates are
not runtime changes. Qualifying images contain the final host/worker code; the last
fixture-only correction lives in the development tool package, which is not shipped
inside those images. Logs here contain deterministic fixture data, not credentials.

**This is deterministic conformance, not model-quality qualification.** There is no
instrumented independent agent-client benchmark in this environment. Model/provider
versions, model context/tool-call budgets and blind authoring success rates remain
unmeasured; AF-09 and A4–A6 stay open. The four-case completion rate in the report
is explicitly deterministic. No paid provider or production effect was used.

Reproduce with [the authoring guide](../../../authoring.md#reproduce-deterministic-acceptance).
The [contract and predeclared thresholds](../../../archive/design/authoring-v1.md) define the
profile and distinguish this delivery from full W19 release acceptance.
