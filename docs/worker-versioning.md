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
   attempts is visible to, and claimable by, only the workers reporting that build.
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

## Choosing a policy

- **`pinned`** (default) suits long-running and journaled work: agent loops, runs
  with waits or sleeps, and anything whose recorded steps must match the code that
  reads them.
- **`auto_upgrade`** suits short or stateless definitions, where taking a fix
  immediately matters more than keeping the code a run started with.

Continue-as-new is the natural upgrade point for a long-lived run: the successor is
a new run, so it pins to the build current at that moment.

Embedded Elixir operations run in the Loom host itself and are not versioned.
