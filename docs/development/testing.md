# Testing

Loom separates deterministic application tests, package/build checks, a bounded provider connectivity
probe, and the not-yet-completed live objective acceptance run.

## Main verification commands

```sh
rebar3 compile
rebar3 eunit
rebar3 xref
rebar3 escriptize
rebar3 release
```

- `compile` validates all seven umbrella applications and dependency ordering.
- `eunit` runs application and wiring tests without requiring live agent services.
- `xref` detects undefined calls. It currently also reports expected unused-export warnings for public,
  behaviour, callback, and dynamically invoked functions.
- `escriptize` must bundle both `loom_cli` and `loom_tui`.
- `release` must include all seven Loom applications plus OTP dependencies.

The scheduler crash-recovery test intentionally terminates a supervised worker. EUnit prints an Erlang
error, crash, and supervisor report for that test; the suite should still end with zero failures.

## Test organization

- `apps/*/test`: unit and application-level integration tests owned by each OTP application.
- `apps/loom/test/loom_wiring_tests.erl`: top-level supervision and public API integration.
- `test/fixtures/toy_repo`: a small Git repository fixture for worktree/merge behavior.
- `test/fixtures/toy_objective.md`: the intended one-task live acceptance objective.

Tests use fake adapter modules and temporary repositories where possible. Normal `rebar3 eunit` should
not call Claude, OpenCode, Ollama, or the network.

## Versioned contract checks

```sh
python3 scripts/check_contracts.py
rebar3 eunit
```

The offline Python check requires `jsonschema` version 4 and validates all bundled schemas and fixture
expectations. The Erlang suite checks graph references, typed outcomes, revision previews, immutable
history and result identity/fencing using the same fixtures. See [contract definitions](../../contracts/README.md).
These checks do not run Propeller or commit revisions to a database.

## Client smoke checks

After `rebar3 escriptize`:

```sh
_build/default/bin/loom --help
```

After `rebar3 release`, start the node and verify:

```sh
_build/default/rel/loom/bin/loom ping
_build/default/bin/loom projects
```

`loom tui` should render interactively on a real terminal. Redirected output should produce a one-shot
snapshot instead.

## Bounded OpenCode/Ollama probe

`scripts/run_e2e.sh` verifies only that one no-tools OpenCode request can reach an Ollama-compatible
provider and return `LOOM_OK`. It does not start Loom, invoke the planner/reviewer, modify a Git
repository, or exercise the project lifecycle.

The default model is `qwen2.5-coder:0.5b` (about 398 MB). Install it once:

```sh
ollama pull qwen2.5-coder:0.5b
scripts/run_e2e.sh
```

By default the script starts a private Ollama server at `127.0.0.1:11435` with a 2048-token context, one
loaded model, one queued/parallel request, quantized KV cache, cloud disabled, and immediate model unload.

| Variable | Default | Effect |
| --- | --- | --- |
| `LOOM_OLLAMA_MODEL` | `qwen2.5-coder:0.5b` | Model used by the probe |
| `LOOM_OLLAMA_HOST` | private `127.0.0.1:11435` | Use an existing Ollama endpoint instead of starting one |
| `LOOM_E2E_TIMEOUT_SECONDS` | `60` | OpenCode command timeout |
| `LOOM_E2E_PULL` | `0` | Set to `1` to pull a missing model |
| `LOOM_E2E_KEEP` | `0` | Set to `1` to retain temporary logs/configuration |

Do not treat success here as proof that a 0.5B model can perform coding work.

## Full workflow acceptance

Full acceptance remains pending: submit a fixed JSON plan through Loom and execute it on Propeller/
Proplets with a real coding harness, verify artifacts/publication, then exercise restart, cancellation,
duplicate delivery and broker interruption. Follow the [implementation plan](../design/implementation-plan.md).
The Markdown toy objective is a historical bootstrap fixture, not a supported submission format.

## Before committing

At minimum:

```sh
rebar3 eunit
git diff --check
```

For application wiring, CLI/TUI packaging, configuration, or release changes, also run `rebar3
escriptize` and `rebar3 release`.
