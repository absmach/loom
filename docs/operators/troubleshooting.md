# Troubleshooting

## An agent cannot discover Loom MCP tools

Loom does not implement an MCP server yet. There is no server command, endpoint or `sys.config` option
to enable, and the coding adapters do not provision Loom tool discovery. Successful CLI authentication,
native Bash execution or a completed cloud coding fixture does not establish MCP support.

Do not point an MCP client at the Erlang RPC node or Ollama generation endpoint; they use different
protocols. See [MCP servers and agent communication](../design/mcp-servers.md) for the design and
implementation checklist. An external server already configured inside a coding CLI is managed by
that CLI's configuration, not by Loom.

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
