# Troubleshooting

## An agent cannot discover Loom MCP tools

Check that the escript and release were rebuilt and that an OpenCode or Claude worker has
`worker_options.mcp.command` pointing at the absolute path of the built escript. The launcher provides
the execution scope; invoking `loom mcp` directly without it reports `Missing execution scope`.
Unsupported adapters and explicit `args` overrides are rejected in MCP mode.

The agent launches a stdio server command; do not configure an HTTP URL pointing at Erlang distribution
or Ollama. `unauthorized`, `expired_scope` and `stale_execution` indicate a revoked/expired connection or
an execution that is no longer running. Start the next authorized execution instead of reusing old
credentials. Verify discovery with the [MCP acceptance runner](../design/mcp-servers.md#acceptance-and-current-evidence).
External servers already configured in a coding CLI retain that CLI's configuration.

## A task is waiting for context

Run `loom requests <project-id>`, then `loom answer <request-id> "answer"` for each blocking request.
The wait is a workflow gate before validation; it is not a hung shell or merge approval prompt. Once all
blocking requests are resolved, Loom starts a new worker execution and preserves prior execution history.
Resumption consumes retry policy, so repeated waits can eventually escalate. Cancelling a waiting task
through the TUI/API prevents its resumption.

## The client cannot start distributed Erlang

Typical message:

```text
Error: cannot start the distributed CLI client; check local networking and EPMD
```

Check that local networking permits Erlang distribution and that EPMD can listen. Verify the release:

```sh
_build/default/rel/loom/bin/loom ping
epmd -names
```

Containers and restrictive sandboxes may deny the required TCP listen operation even on localhost. Run
the release and client in an environment that permits Erlang distribution.

## The service is unavailable

Confirm that the release is running and that node name and cookie match:

```sh
_build/default/rel/loom/bin/loom ping
LOOM_NODE=loom@host LOOM_COOKIE=loom_cookie _build/default/bin/loom projects
```

The hostname part must use the short hostname because the supplied VM configuration uses `-sname`.

## Submission reports `executable_not_found`

The default planner runs `claude`. Install the configured planner command and make it visible in the
release process's `PATH`, or select another module/command in `planner.adapter` and
`planner.adapter_options`.

Loom does not install, authenticate, or configure external agent CLIs.

## Tasks remain `ready`

`scheduler_enabled` defaults to `false`. Set it under `loom.planner.project_options`, rebuild/restart the
release, and submit a new project.

If scheduling is enabled, inspect capacity in the TUI. The task may be queued because all worker slots
are occupied or denied because a budget is exhausted.

## Tasks remain `validating` or `reviewing`

The current lifecycle does not automatically bypass disabled stages. For automated progression, enable
both `validation_enabled` and `review_enabled`, provide at least one suitable validation command, and
configure the review adapter.

An already-running project keeps the options with which it was created; restart and resubmit after
configuration changes.

## Worker or validation command cannot be found

Local runtime lookup uses the release process's `PATH`. Check `opencode`, validation executables, and any
custom adapter command from the same shell that starts the release.

Validation commands run in the task worktree when a repository is configured. Use argument arrays rather
than shell syntax unless the configured executable is explicitly `sh`.

## Merge fails

Common causes include:

- `repo_path` or task worktree is missing;
- the target checkout has uncommitted changes;
- the base or target branch does not exist;
- rebase or merge conflicts;
- the worker did not commit its changes.

Loom aborts failed rebases and merges. Conflict details appear in task events and the TUI. The current
TUI exposes escalation actions, but merge retry is not yet a public operator action.

## The TUI prints once and exits

This is expected when Loom cannot detect a usable terminal—for example, output is redirected, `TERM` is
unset or `dumb`, or terminal dimensions are unavailable. Run it directly in an interactive terminal.

In some restricted pseudo-terminals the display remains interactive but input is cooked, so press Enter
after a key.

## The TUI leaves the cursor hidden

Normal exits restore the alternate screen and cursor. After a hard kill or terminal failure, reset the
terminal with:

```sh
stty sane
printf '\033[?25h\033[?1049l'
```

## Projects disappear after restart

This is expected in the current MVP. `loom_store_ets` is in-memory and there is no supervisor recovery
from stored projects. Persistent storage and recovery are deferred.

## Ollama consumes too many resources

The repository's `scripts/run_e2e.sh` is deliberately bounded: one small model, one request, one parallel
slot, a small context, quantized KV cache, and immediate unload. It is only an OpenCode/Ollama
connectivity probe—not a Loom workflow.

Do not run a larger Ollama server merely to test Loom's control plane. See [Testing](../development/testing.md)
for the exact probe and environment variables.
