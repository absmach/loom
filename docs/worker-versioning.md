# Worker versioning

Runs can last days: an agent waits for an approval, sleeps, or waits for a message.
If new worker code is deployed while a run is paused, its next steps would run on
code it did not start with. At best the run then stops with `journal_divergence`;
at worst it does something subtly different. Worker versioning keeps each run on
the worker build it started with, while new runs start on the new build.

## How it works

1. Each remote worker reports a build ID, such as a release tag or commit, with
   discovery and claims.
2. An operator sets the scope's **current build**.
3. A run submitted while a build is current is **pinned** to it. Each of its remote
   attempts is visible to (in discovery and a run's pending list), and claimable
   by, only the workers reporting that build.
   A worker of another build, or one that reports no build, gets
   `placement_mismatch`. Children (child steps, `map` items, runtime spawns) inherit
   their parent's pin.
4. A run with no pin follows the current build attempt by attempt. That covers runs
   submitted while no build was current and runs of a definition with
   `versioning: auto_upgrade`. Its queued attempts move to the new build as soon as
   the current build changes.
5. With no current build set, any worker claims any attempt, as before.

A run's summary reports its `worker_build` (null when unpinned), and each remote
attempt records the `worker_build` of the worker that claimed it.

```js
const worker = new Worker(client, handlers, { buildId: process.env.GIT_SHA });
```

```python
worker = Worker(client, handlers, build_id=os.environ["GIT_SHA"])
```

```go
worker := &loom.Worker{Client: client, Handlers: handlers, BuildID: os.Getenv("GIT_SHA")}
```

Elixir workers take `build_id:`, and push endpoints take `build_id` in their
configuration.

## Deploying a new build

1. Start workers of the new build next to the old ones. The new workers claim
   nothing pinned to the old build.
2. Make the new build current:

   ```sh
   curl -X POST $LOOM/v1/admin/worker-build -H "authorization: Bearer $OPS" \
     -d '{"command_id":"deploy-v42","expected_revision":7,"current":"v42","reason":"release v42"}'
   ```

   Read `expected_revision` from `GET /v1/admin/worker-build`. New runs, scheduled
   occurrences, triggered runs, replays and continue-as-new successors now pin to
   `v42`.
3. Wait for the old build to drain: `GET /v1/runs?worker_build=v41&status=running`
   lists its active runs, including paused ones. Also check the `held` and
   `waiting_for_approval` statuses.
4. Stop the old workers.

To roll back, make the old build current again: new runs pin to it, and runs
already pinned to the new build stay there. To stop versioning, set `current` to
null. Runs that are already pinned keep their pin.

If an old build's workers are gone for good, its pinned runs wait. Cancel them and
start them again with [run replay](execution-primitives.md), which pins the new run
to the current build. A definition whose steps tolerate code changes can use
`versioning: auto_upgrade` instead.

## Rolling out a build gradually

Instead of moving every new run to a new build at once, ramp it: a share of new
runs pins to the candidate while the rest stay on the current build, and Loom
rolls the candidate back by itself if too many of its runs fail.

```sh
curl -X POST $LOOM/v1/admin/worker-build -H "authorization: Bearer $OPS" \
  -d '{"command_id":"ramp-v43","expected_revision":8,"current":"v42","reason":"canary v43",
       "ramp":{"build":"v43","percent":10,"rollback":{"min_runs":20,"max_failure_percent":25}}}'
```

```elixir
Loom.set_worker_build(instance, ctx, %{schema_version: 1, command_id: "ramp-v43",
  expected_revision: 8, current: "v42", reason: "canary v43",
  ramp: %{build: "v43", percent: 10, rollback: %{min_runs: 20, max_failure_percent: 25}}})
```

- **Which runs.** `percent` (1–99) of new pinned runs pin to the ramp's build. The
  choice hashes the scope and the submission's `command_id`, so a retried
  submission lands on the same build. Children take their parent's build, and
  `auto_upgrade` runs keep following the current build. Start workers of both
  builds.
- **Watching it.** `GET /v1/admin/worker-build` shows the `ramp` with its
  `completed` and `failed` counts. A ramped run counts once it finishes completed
  or failed, and only if a worker of the ramp's build ran one of its attempts: a
  run refused at admission, cancelled, suspended or never claimed says nothing
  about the build. List `GET /v1/runs?worker_build=v43` for the runs themselves.
- **Raising it.** Send the same `ramp` with a higher `percent`; the counts carry
  on. A new `build` starts a new ramp with fresh counts.
- **Promoting it.** Make its build `current` (`"current":"v43"`, without `ramp`):
  the ramp ends and every new run takes the new build. `"ramp": null` ends a ramp
  without promoting it. A command without `ramp` keeps the running one.
- **Automatic rollback.** With `rollback`, once at least `min_runs` ramped runs
  have been counted and at least `max_failure_percent` of them failed, Loom ends
  the ramp in the same commit as the run that tipped it. New runs go back to the
  current build, the setting's revision moves on (an operator holding the old
  revision gets `stale_revision`), `actor_id` is `loom`, and `rolled_back` keeps
  the build, percent and counts. A `build_rolled_back`
  [notification](../packages/loom_elixir/README.md#built-in-alert-channels), when
  configured, names that run and carries the counts; built-in alert channels page
  it as an incident of its own.
- **Rollback on scores.** Runs can complete and still be worse. With
  `"rollback": {"score": {"name": "quality", "min_scores": 20, "below": 0.7}}`
  (alone, or with `min_runs` and `max_failure_percent`), every
  [score](execution-primitives.md#run-scores) of that name given to a run of the
  ramp counts; once there are `min_scores` and their average is below `below`, the
  ramp rolls back the same way, in the commit of the score that tipped it.
  `ramp.scores` and `rolled_back.scores` show the `count` and `sum`.
- **After a rollback.** Runs already on the ramp's build keep their pin. Cancel
  them, or let them finish and [recover](#recovering-from-a-bad-build) them;
  recovery is refused with `bad_build_is_ramping` while a ramp still sends runs to
  the bad build.

## Recovering from a bad build

A build that shipped a bug leaves behind runs that failed, or completed with
wrong results, because of it. After making a good build current, rewind them
onto it in one command:

```sh
curl -X POST $LOOM/v1/admin/worker-build/recover -H "authorization: Bearer $OPS" \
  -d '{"command_id":"recover-v42","bad_build":"v42","reason":"v42 corrupts invoices"}'
```

```elixir
Loom.recover_build(instance, ctx, %{schema_version: 1, command_id: "recover-v42",
  bad_build: "v42", reason: "v42 corrupts invoices", statuses: [:failed, :completed]})
```

- **Which runs.** The runs a worker of the bad build claimed an attempt of,
  pinned to it or not, in the chosen `statuses` (default `failed`; also
  `completed`, `cancelled`, `rejected`), newest first, at most `limit` (default
  50), or exactly the runs named in `workflow_ids`. The set is fixed when the
  command is first accepted.
- **Child runs.** A child the bad build touched is recovered through its top run
  (whose status is the one that counts): the step that started the child runs
  again and starts a new one. A run started by continue-as-new
  is recovered through the earlier run when recovering that one continues again.
- **More runs than the limit.** A run is recovered from a build once. Send the
  command again with a new `command_id` until it returns no rows: each one takes
  the next runs. To repeat a run that was already recovered, rewind it.
- **What runs again.** Each run is [rewound](execution-primitives.md#rewind-from-a-step)
  from the first step the bad build touched. Every other step it
  touched, even on a parallel branch, runs again too, with every step after
  them. Steps the bad build never touched keep their results, so good work is not
  repeated. Rerun steps start with a fresh journal by default (`journal: "reuse"`
  keeps recorded calls whose input matches), so nothing the bad build recorded is
  trusted. Each new run reports `rewound_from` and pins to the current build.
- **Results.** The reply is a bulk command view (`GET /v1/bulk-commands/:id`): one
  row per run, `accepted` with the rewind receipt (the new `workflow_id`,
  `rerun_steps`, `reused_steps`) or `rejected` with `run_not_finished` (cancel it
  first, then recover with `statuses: ["cancelled"]`), `status_not_selected`,
  `no_attempt_on_build`, `already_recovered` (`recovered_as` names the new run) or
  `recover_parent_run` (`parent_workflow_id` names the run to recover instead of
  this child). Without `workflow_ids`, only runs that cannot be rewound are
  reported rejected, and they do not use up the limit. Sending the same command
  again returns the same rows and continues a batch that ran out of time.
- **Safety.** A rewind never lands on the same code: recovery is refused with
  `bad_build_is_current` while the bad build is still current, and with
  `current_build_required` while no build is, since any worker could then claim
  the rerun. If the runs cannot be read, the command fails and fixes nothing: send
  it again. A run whose
  compensation ran ([sagas](execution-primitives.md#sagas-undo-completed-work)) reruns
  its undone steps too. A rewind that would repeat an uncertain effect outside the
  rerun part is rejected per run, as for any rewind. The operator role
  (`recover_build`) and per-run rewind authority are both required.

Temporal's batch reset can take workflows back to before a bad binary's first
workflow task, replaying everything after it. Loom picks each run's own first bad
step and reruns only the steps that build touched, plus the steps after them.

## Choosing a policy

- **`pinned`** (default) suits long-running and journaled work: agent loops, runs
  with waits or sleeps, and anything whose recorded steps must match the code that
  reads them.
- **`auto_upgrade`** suits short or stateless definitions, where taking a fix
  immediately matters more than keeping the code a run started with.

Continue-as-new is the natural upgrade point for a long-lived run: the successor is
a new run, so it pins to the build current at that moment.

Embedded Elixir operations run in the Loom host itself and are not versioned.

## Changing code while runs are in flight

Pinning keeps old runs on old code. To ship a change to a journaled step that also
applies to runs already in flight (with `auto_upgrade`, or in embedded Elixir
operations, which are not versioned), branch on a patch marker:

```python
if ctx.patched("dedupe-results"):
    results = ctx.step("dedupe", "read_only", lambda: dedupe(found))
else:
    results = found
```

`ctx.patched(change_id)` (`await ctx.patched(...)` in JavaScript, `c.Patched` in Go,
`Loom.Journal.patched/2` in Elixir) is `true` the first time a step reaches it,
unless an earlier attempt of that step already went past this point under code
without the marker, that is, it recorded calls this attempt has not replayed. Then
it is `false`, and the run keeps calling what it called before, so its journal stays
consistent instead of diverging. An attempt that crashed before reaching the marker
does not count: it went no further. The answer is recorded as the step's journal
entry `patch:<change_id>`, so every later attempt takes the same branch. A rewind is
a new run of the step and takes the new branch.

Once no run that started on the old code remains, delete the old branch and keep
the call, or remove both. Temporal's `patched`/`getVersion` decide the same way from
workflow history; Loom decides per step, from its journal.

## Checking a change against recorded runs

Before deploying a change to a journaled step, replay recorded runs against the
new code. A replay runs the handler with the step's recorded input, and Loom
answers each journal request it makes (`step`, sleeps, waits, asks, spawns,
patch markers) from what the run recorded, after normalizing and digesting it
exactly as a real attempt's request. No call runs, nothing is written and the
run is not touched:

```python
from loom_worker import Client, replay

report = replay(Client(url, token), run_id, "agent", research)
assert report["status"] == "ok", report["divergences"]
```

`replay(client, runId, stepId, handler)` in JavaScript, `loom.Replay(ctx, client,
runID, stepID, handler, codec)` in Go and `Loom.Testing.replay(instance, context,
run_id, step_id, module, options)` in Elixir do the same; pass the workers'
payload codec when payloads are encrypted. The report's `status` is:

- `ok`: the code asked for what the run recorded. With `completed` it returned
  (its `result` is in the report); otherwise it stopped at `stopped_at`, where the
  recording ends: a call the run had not made yet, or a pause still waiting.
- `diverged`: a real attempt of this run would get `journal_divergence` (or take a
  different path). Each divergence names the `key` and `reason`:
  `input_changed`, `effect_changed` or `kind_changed` (the call under that key
  changed, with the `recorded` kind and effect), `not_recorded` (a call the run
  never made, while recorded calls are still ahead or the step had finished) or
  `not_requested` (a finished step's recorded call the new code no longer makes).
  Guard such a change with a [patch marker](#changing-code-while-runs-are-in-flight):
  an unrecorded marker answers `false` while recorded calls are ahead, as a real
  attempt does, so the run keeps its old path.
- `crashed`: the code raised before the recording ended (the error is in `result`).

Replay a sample of recent runs per operation in CI, for example from
`GET /v1/runs?status=completed` and the runs still waiting. Code that catches
errors must rethrow the one that stops the replay, as it does a `Yield`. On the
wire: `GET /v1/runs/:id/steps/:step/replay` returns the recorded envelope and
step status, and `POST /v1/runs/:id/steps/:step/replay-check` answers one journal
request (`request`, the keys `requested` before it) or `done`; both need read
access to the run.

