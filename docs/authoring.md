# Author a Loom workflow

Start here to create, deploy and diagnose a workflow through public contracts.
An agent connected to a [durable server's MCP endpoint](durable-server.md#from-an-agent-or-a-script)
needs none of the tools below: it can read the guide, check, deploy and run a workflow there.
You need Elixir 1.17+, OTP 27+ and Python 3.9+ on the supported Linux host. Docker is needed only for the remote
Compose development host. No model provider, UI action or production service is
required. Current verification uses Elixir 1.20.2 / OTP 29.

From a Loom checkout, install the development tool dependencies once:

```sh
(cd packages/loom_authoring && mix deps.get && mix compile)
python3 scripts/loom_dev.py discover
python3 scripts/loom_dev.py schema
python3 scripts/loom_dev.py scaffold coding /tmp/my-workflow
python3 scripts/loom_dev.py validate /tmp/my-workflow/workflow.json
python3 scripts/loom_dev.py test /tmp/my-workflow/workflow.json
```

Use `scaffold agentic DIRECTORY` for a bounded repair loop, named signal wait,
child workflow, approval and fixture publication. Use `scaffold document DIRECTORY` for extraction, parallel check/label branches,
approval and fixture publication. Destination directories must not already exist.
The scaffold contains a workflow definition, input, exact fixture expectations and
an editable operation module. The coding fixture checks source text without executing
it. The document publication is a deterministic receipt, not external publication.

`test` compiles the trusted local `operation.ex` and runs it through the public SDK
on disposable ETS storage. It checks outputs, submission replay and explicit fixture
gate decisions. It does not prove PostgreSQL durability or remotely install that
module. A fixture's `approve_gates` is an explicit local test policy, never an approval
for a real run. Unlisted gates fail the test. Operation source must implement
`result(envelope)` and return outcome, output and receipt_ref as shown in the scaffold.

Edit `workflow.json`; for example, change the coding verifier's dependency to
`missing`. `validate` returns `unknown_dependency` at `/steps/1/dependencies/0`.
Restore it to `generate`, then validate and test again. Change the generator's source
so the expected marker is absent to exercise a real failed check. The report identifies
failed steps and mismatched outputs. Revise the source and rerun the fixture.

All command responses are JSON on stdout; logs go to stderr. Invalid definitions,
failed fixtures and failed commands exit nonzero. Successful HTTP submission is only
acceptance. `inspect` reports the actual run status. Transport errors are unknown
outcomes: replay **the identical command ID, host run ID, workflow version and input**.
Do not create a fresh ID to retry a timed-out submission.

## Run against the local Compose stack

The [Compose stack](getting-started.md) provides PostgreSQL, the API/dashboard and an
independent deterministic worker. These six `authoring.*` operation versions are
already packaged. Start the stack, then put your workflow into the folder it serves:

```sh
python3 scripts/compose.py up
python3 scripts/loom_dev.py register /tmp/my-workflow/workflow.json .local/compose/workflows
export LOOM_TOKEN_FILE="$PWD/.local/compose/app.token"
export LOOM_URL=http://127.0.0.1:4117
python3 scripts/loom_dev.py discover --remote
python3 scripts/loom_dev.py validate /tmp/my-workflow/workflow.json --remote
python3 scripts/loom_dev.py run /tmp/my-workflow/workflow.json \
  --command-id my-workflow-1 --host-run-id my-workflow-1
python3 scripts/loom_dev.py inspect RUN_ID
python3 scripts/loom_dev.py inspect RUN_ID --step STEP_ID --attempt ATTEMPT_ID
```

The server offers a new version within seconds, without a restart; a changed file under
an existing name and version is refused. If you serve a folder of your own (`--workflows`),
register into that one. Workflows can also be [deployed over the API](durable-server.md#from-an-agent-or-a-script).
They are data: the server never accepts executable code. `run` compares your local definition digest with the currently
visible registered version before submitting it.

A remote document run waits for an approval. Review it in the dashboard, or use
`Loom.Client.Commands.decide_gate`/`Loom.Client.decide_gate` with a reference to the review
behind the decision. The CLI does not approve anything by itself. The local fixture test remains entirely scriptable.

## Definitions in code

Python, JavaScript and Go build the same workflow-v1 definitions in code, next to
the handlers that run their steps, and write the JSON files a host or the [dev
server](getting-started.md#local-development-server) loads:

```python
from loom_worker.definitions import Workflow

research = (
    Workflow("research", "1", input_schema={"type": "object", "required": ["topic"]})
    .operation("plan", "agent.plan", "1", retry={"max_attempts": 3})
    .wait("approval", "approved", timeout_ms=86_400_000, after="plan", on_timeout="continue")
    .operation("write", "agent.write", "1", after="approval",
               run_if={"step": "approval", "path": ["timed_out"], "equals": False}))
```

```js
import { Workflow } from "loom-sdk/definitions";
export const research = new Workflow("research", "1")
  .operation("plan", "agent.plan", "1", { retry: { max_attempts: 3 } })
  .wait("approval", "approved", 86_400_000, { after: "plan", on_timeout: "continue" });
```

```go
research := loom.NewWorkflow("research", "1").
	Operation("plan", "agent.plan", "1", loom.Set("retry", map[string]any{"max_attempts": 3})).
	Wait("approval", "approved", 24*time.Hour, loom.After("plan"), loom.Set("on_timeout", "continue"))
```

- **Steps:** one method per kind (`operation`, `wait`, `sleep`, `gate`, `child`,
  `map`, `loop`, `service`), taking the step ID, its required fields, `after` (the
  dependencies) and any other field of that kind under its workflow-v1 name
  (`run_if`, `retry`, `output_schema`, `timeout_ms`, `placement`, `spawn`, ...).
  Top-level fields (`description`, `input_schema`, `flow`, `cancel_on`,
  `on_failure`, ...) go to the constructor (`With` in Go). Nested definitions may
  be workflow objects. Limits default to 64 steps, 3 attempts, one day, 64 KiB of
  output and no cost budget; set `limits` (`Limit` in Go) for the rest.
- **Checks:** building checks step IDs, dependencies and cycles. `validate(client)`
  returns the server's full report (`valid`, `diagnostics` with JSON Pointer paths,
  `definition_digest`) against the operations it can see.
- **Files:** `save(dir)` writes `<name>-<version>.json` (sorted keys, so the same
  definition gives the same file); `export(workflows, dir, operations=...)`
  (`exportWorkflows`, `ExportWorkflows`) writes several and, optionally, the dev
  server's `operations.json`. From the command line: `python -m
  loom_worker.definitions MODULE DIR` or `loom-workflows MODULE DIR` writes every
  workflow a module defines.
- **Deployment:** the files are deployment configuration, loaded at startup; the
  API never accepts definitions. Changing a definition means a new
  `definition_version`; keep old versions registered while runs use them.

The three SDKs produce identical JSON for the same definition (their tests share
one fixture), so a team can move a workflow between languages unchanged.

## Contracts and versions

`workflow-v1` supports operation, gate, loop, wait, sleep, child and map steps, dependencies,
finite limits and native repair declarations. Existing `fixed-v1` definitions remain
valid without source changes. Child definitions use the same schema recursively. Fetch the schema
for precise fields; native validation also enforces graph and byte limits that JSON
Schema alone cannot express. UTF-8 byte limits may be stricter than character limits.
Definitions are limited to 128 KiB, 256 authored steps, and 32 returned diagnostics.

A definition may carry a `description` (up to 2 KiB) and an `input_schema`, a
subset of JSON Schema: `type`, `properties`, `required`, `additionalProperties`,
`items`, `enum`, `const`, numeric and length bounds, `minItems`/`maxItems`,
`anyOf`/`allOf`/`oneOf` and annotations. Other keywords (such as `$ref` or
`pattern`) are rejected as `unsupported_keyword` rather than ignored. Every
submission's input must satisfy it (`invalid_input` with the input path), and the
[MCP endpoint](../packages/loom_server/README.md#workflows-as-mcp-tools) publishes
both, so agents can call the workflow as a typed tool.
Paths use JSON Pointer with zero-based array indices. An operation step may carry
an `output_schema` in the same subset: see
[output validation](execution-primitives.md#output-validation).

Local validation uses the example contracts; pass `--catalogue FILE` to validate
and test your own public operation contracts (a JSON array with operation/version
and optional effect, reserve_microunits, input_schema and output_schema). Remote validation uses currently visible
registered operations and host-published step-input schemas. Neither grants runtime
permission or guarantees valid workflow-level input. Inspect the operation module's
handling of `input.workflow`, `input.step` and `input.dependencies`. Outputs are
checked against public schemas during fixture tests.

Change `definition_version` when semantics change. Registration refuses different
content under the same name/version. `diff BEFORE AFTER` emits both canonical sources
and flags an immutable-version conflict. New registrations do not rewrite old runs.
A changed operation implementation needs a new operation version, matching public
contract and a reviewed host/worker rebuild; editing a local scaffold never replaces
remote worker code. The six supplied operations are reusable examples, not a runtime
code-upload mechanism.

For embedded authors, use `Loom.Workflow` builders and `Loom.Authoring.encode/1`,
`decode/1`, `validate/2` and `schema/0`. For independent applications, use
`Loom.Client.authoring_schema/1`, `authoring_catalogue/2`, and `validate_definition/2`.
Catalogue pages contain at most 20 rows. Follow `next_cursor` only when `has_more`;
restart discovery after `stale_cursor`. A missing operation may be unavailable or
unauthorized. Ask the host maintainer; do not widen credentials to bypass it.

## Recovery

The independent worker durably records original execution and completion identities.
After a lost response, replay the same submission or inspect the retained attempt.
Worker recovery reads its existing effect receipt; it never reruns an uncertain
operation. Missing receipts remain `unknown`. Follow the existing
[client recovery contract](../packages/loom_client/README.md) for explicit inspection
and recovery. Local fixture success alone is not proof an external effect happened.

Branch with `"run_if": {"step": "review", "path": ["timed_out"], "equals": true}` on a
step whose dependencies include `review`; use `"not_equals"` for the other branch,
or any other [condition](execution-primitives.md#conditions) operator (`"gte"`,
`"in"`, …).
A wait with `"on_timeout": "continue"` outputs `{"timed_out": true}` instead of
failing, and `{"kind": "sleep", "duration_ms": 60000}` pauses without a worker.

For transient failures, declare `"retry": {"max_attempts": 3, "initial_delay_ms": 1000}`
(optional `backoff_factor`, `max_delay_ms`) on an operation step. Validation against
a catalogue reports `retry_effect_not_permitted` unless the operation's catalogue
entry has `automatic_retry: true` (always for `read_only` and `idempotent_mutation`;
for `billable` only with host consent); submission enforces the same rule.
`max_attempts` includes the first attempt and cannot exceed `limits.max_attempts`.
Workers make a failure final with `"retryable": false` and can request a longer
wait with `"retry_after_ms"`.

`diagnose RUN` reports the authorized revision, continuation, gates and exact-attempt
evidence references without changing state. Unknown outcomes remain unknown. Validation
and packaged artifacts include declared limits, nested controls and catalogue effects;
these are ceilings and metadata, not a prediction of cost or a grant of authority.

## CLI and MCP

Install `scripts/requirements-authoring.txt` into your Python environment. The shared
JSON CLI and [stdio MCP server](tools.md) expose the same tools:

```sh
python3 scripts/loom.py tools
python3 scripts/loom.py tools loom_api_signal
python3 scripts/loom.py call loom_api_get arguments.json
python3 scripts/loom.py mcp
```

HTTP tools use `loom_api_` plus the published OpenAPI operation ID, including signals,
approvals, recovery, schedules and administration. Arguments separate `path`, `query`,
`header` and `body`; `tools NAME` gives the exact schema. For example:
`{"path":{"run":"RUN_ID"}}` is the input for `loom_api_get`.
Development tools use `loom_dev_` names; `loom_dev_validate` takes `{"file":"workflow.json"}`.
Credentials come from host configuration, never tool arguments. The server rechecks
roles, scopes, evidence and revisions. Tool discovery is an interface catalogue;
it does not assert that the current credential may execute every listed action.

## Reviewed artifact deployment

`register` remains a trusted development shortcut. For a reviewed deployment:

```sh
python3 scripts/loom_dev.py package workflow.json artifact.json --remote
python3 scripts/loom_dev.py promote artifact.json
# Also wait until the server offers it:
python3 scripts/loom_dev.py deploy artifact.json
```

Packaging binds the canonical definition, its native digest, operation versions,
published input/output contracts, effects and reservation metadata. It writes a new
artifact file and prints its `artifact_digest`. Packaging does not approve deployment.

The host operator reviews this artifact and provisions `LOOM_PROMOTION_POLICY_FILE`
outside the agent's writable workspace. Example host-owned policy:

```json
{
  "schema_version": 1,
  "target": "owned-development",
  "registry_directory": "/absolute/trusted/workflows",
  "approved": [{
    "artifact_digest": "DIGEST_FROM_PACKAGE",
    "receipt_ref": "HOST_REVIEW_REFERENCE",
    "expires_at_unix_ms": 1900000000000
  }]
}
```

The target service uses `LOOM_URL` and `LOOM_TOKEN_FILE`. Promotion rechecks its current
schema and visible operation contracts, verifies an unexpired exact-artifact review,
and atomically stages immutable JSON in the configured registry. Changed contracts,
tampering, expired/missing review and version conflicts are rejected. The review file
and registry must be writable only by the trusted deployment operator; a filename or
agent-authored review is not an authorization boundary. Use a separate deployment
process/user when the author can execute local code or shell commands.

A durable server deploys what is staged in its folder by itself. `deploy ARTIFACT` rechecks
promotion, stages the artifact and waits up to 15 seconds until the server offers exactly
that digest; only then does it report `active`. For another host, the operator may add
`"activation_command": ["/absolute/trusted/deploy-script"]` to the policy, which is run
after staging. This fixed command must return only after the service is ready and be safe
to run again after an ambiguous result. Transport errors/timeouts remain unknown; inspect before repeating deployment.

A `staged` receipt is not activation. On a host that does not follow its folder, use its
deployment procedure, then check discovery for the exact name/version/digest. `run` checks that binding again.
Retain earlier registered versions while their runs or schedules need them. Staging
a new version neither rewrites waiting runs nor replaces worker executables. Worker
code changes still require a reviewed worker build and new operation version.

## Advanced fixtures

Loops require explicit `max_iterations` and `max_no_progress`. A verification operation
returns receipt-backed progress with candidate/progress digests and a `satisfied` or
`repair` decision; the engine and host policy decide whether repair is allowed. The
agentic example makes one repair, then skips the unused tail. Children share ancestor
spending and deadline constraints. Waits need a named signal and finite timeout.

Fixture `signals` maps step IDs to `{"name":"reviewed","value":{"approved":true}}`.
Fixture `children` maps child step IDs to their own fixture decisions when needed.
These are explicit local test inputs. Real signals use `loom_api_signal` with the
observed revision and stable command ID; real gates require host-issued evidence.

Deterministic qualification and model-based authoring quality are separate. The
[batch 1 delivery record](archive/design/authoring-batch1.md) records the current gates;
no independent-agent completion claim follows from successful scripted tests.

## Reproduce deterministic acceptance

After fetching the dependencies of `loom_authoring`, `loom_server` and
`examples/sample_worker`, install Python `jsonschema` (qualification used 4.26.0).
The runtime CLI itself needs only Python's standard library.

```sh
docker build --target server -t loom-af1-server -f docker/Dockerfile .
docker build --target worker -t loom-af1-worker -f docker/Dockerfile .
python3 scripts/check_authoring.py --output /tmp/a-new-af1-report
```

The runner retains source/toolchain/image identities, command outputs, deliberate
failures and timing. It checks schema freshness, scoped HTTP/recovery contracts,
fresh consumer scaffolds, registration, durable execution, gate decisions, exact
submission replay and restart. It creates its own credentials and Compose project
and removes only those resources. Existing local stack data is left in place.
Reports distinguish deterministic conformance from the unmeasured model-authoring
benchmark. The JSON command response is capped at 256 KiB; use exact attempt reads
when an inspection is too large.
