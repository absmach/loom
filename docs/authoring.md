# Author a Loom workflow

Start here to create and diagnose a fixed workflow through public contracts.
You need Elixir 1.17+, OTP 27+ and Python 3. Docker is needed only for the remote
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

Use `scaffold document DIRECTORY` for extraction, parallel check/label branches,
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

## Run against the local Compose host

The [Compose stack](docker-compose.md) provides PostgreSQL, the API/dashboard and an
independent deterministic worker. These six `authoring.*` operation versions are
already packaged. Register your workflow as trusted local host configuration:

```sh
python3 scripts/loom_dev.py register /tmp/my-workflow/workflow.json .local/compose/authoring
python3 scripts/compose.py up
export LOOM_TOKEN_FILE="$PWD/.local/compose/app.token"
export LOOM_URL=http://127.0.0.1:4117
python3 scripts/loom_dev.py discover --remote
python3 scripts/loom_dev.py validate /tmp/my-workflow/workflow.json --remote
python3 scripts/loom_dev.py run /tmp/my-workflow/workflow.json \
  --command-id my-workflow-1 --host-run-id my-workflow-1
python3 scripts/loom_dev.py inspect RUN_ID
python3 scripts/loom_dev.py inspect RUN_ID --step STEP_ID --attempt ATTEMPT_ID
```

On a fresh installation, run `python3 scripts/compose.py init` **before** registration
so initial credential creation sees an empty state directory. On an already built
stack, loading another definition only requires
`docker compose --env-file .local/compose/compose.env restart loom`.
The read-only mounted registration directory is read at host startup, up to 32 files.
Do not modify those files while the host starts. The API never accepts uploaded
executable code. `run` compares your local definition digest with the currently
visible registered version before submitting it.

A remote document run waits for a real host-authorized approval. Review it in the
existing dashboard, or use `Loom.Client.Commands.decide_gate`/`Loom.Client.decide_gate` with
an approval receipt issued by your trusted host. The CLI does not invent approval
receipts. The local fixture test remains entirely scriptable.

## Contracts and versions

`fixed-v1` supports operation/gate steps, dependencies, finite limits and native
repair declarations. Native loop/wait/child semantics remain available in the SDK,
but this authoring profile returns `unsupported_feature` for them. Fetch the schema
for precise fields; native validation also enforces graph and byte limits that JSON
Schema alone cannot express. UTF-8 byte limits may be stricter than character limits.
Definitions are limited to 128 KiB, 256 authored steps, and 32 returned diagnostics.
Paths use JSON Pointer with zero-based array indices.

Local validation uses the example contracts. Remote validation uses currently visible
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

Full MCP tools, artifact promotion, broader authoring semantics, two-client
portability and model-quality qualification remain A4–A6. See the
[AF1 contract and measured evidence](internal/design/authoring-v1.md).

## Reproduce deterministic acceptance

After fetching the dependencies of `loom_authoring`, `loom_server` and
`examples/sample_worker`, install Python `jsonschema` (qualification used 4.26.0).
The runtime CLI itself needs only Python's standard library.

```sh
docker build --target host -t loom-af1-host -f docker/Dockerfile .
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
