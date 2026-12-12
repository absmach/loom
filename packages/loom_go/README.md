# Loom Go SDK

Run [Loom](../../README.md) remote operations from Go. A worker claims attempts,
renews their leases and reports outcomes. Inside a handler, the journal (`Step`,
`Sleep`, `Wait`, `Receive`, `Spawn`, `Join`) lets a later attempt reuse completed
work instead of repeating it. Standard library only; Go 1.22+.

## Install

```sh
go get github.com/absmach/loom/packages/loom_go
```

## Run a worker

Register the operation in the host with `dispatch: :remote` and `journaled: true`,
give the worker a worker credential, and run it:

```go
import loom "github.com/absmach/loom/packages/loom_go"

worker := &loom.Worker{
    Client:      loom.NewClient(os.Getenv("LOOM_URL"), os.Getenv("LOOM_WORKER_TOKEN")),
    Concurrency: 4,
    Handlers: map[loom.Operation]loom.Handler{
        {Name: "agent.research", Version: "1"}: research,
    },
}
log.Fatal(worker.Run(ctx, 500*time.Millisecond)) // idle discovery waits for new work; 500 ms is the fallback poll
```

## Write a handler

```go
func research(c *loom.Context) (any, error) {
    var input struct{ Topic string }
    if err := c.WorkflowInput(&input); err != nil {
        return nil, err
    }
    plan, err := loom.Step(c, "plan", loom.Billable, func(s loom.StepInfo) (Plan, error) {
        return model.Plan(c.Context(), input.Topic, s.IdempotencyKey)
    })
    if err != nil {
        return nil, err // a Yield, a StepError, or an error that leaves the entry open
    }
    if err := c.Sleep("cool-down", time.Minute); err != nil {
        return nil, err // the first call yields: the step resumes on a new attempt
    }
    msg, err := c.Receive("feedback", time.Hour) // the next message sent to the run
    if err != nil {
        return nil, err
    }
    return map[string]any{"plan": plan, "feedback": msg}, nil
}
```

| Call | Behavior |
| --- | --- |
| `loom.Step(c, key, effect, fn, loom.StepOptions{Input, Reconcile})` | Runs `fn` once and records its JSON result; later attempts get the record back. Return `&loom.StepFailure{Result}` to record a failure (`*loom.StepError` now and later). Any other error leaves the entry open, and Loom decides recovery from the effect (`ReadOnly`, `Billable`, `IdempotentMutation`, `UncertainMutation`). `Reconcile(idempotencyKey)` settles an uncertain effect a lost attempt left open; if nothing can tell, the call is recorded uncertain and `Step` returns `*loom.EffectUncertain` (also a `*loom.StepError`) now and later, never running it again. Unhandled, it fails the step. |
| `StepOptions{Compensate: &loom.Compensation{Operation, Version, Input}}` | Register the call's [saga](../../docs/execution-primitives.md#sagas-undo-completed-work) undo: if the run fails, is cancelled or rejected after the call completed (or with an uncertain outcome), a compensation run calls that operation, newest undo first. |
| `c.Sleep(key, d)`, `c.SleepUntil(key, t)` | Pause without holding the worker, for at most a year. |
| `StepOptions{Cache: &loom.CacheOptions{TTL: d}}` | Reuse a result another run recorded for the same input ([cross-run cache](../../docs/execution-primitives.md#cross-run-cache)); read-only and billable calls. |
| `StepOptions{CircuitBreaker: "openai"}` | Hold the call while the instance's [circuit breaker](../../docs/execution-primitives.md#circuit-breakers) is open: wait in the worker up to `Wait` (default 10 s), then pause the step. A non-`*StepFailure` error from `fn` counts as a dependency failure. |
| `c.GetMemory(key, store, k)`, `c.PutMemory(key, store, k, v, &loom.MemoryOptions{ExpectedRevision: &r, TTL: d})`, `c.DeleteMemory`, `c.UpdateMemory(key, store, k, fn, 0)`, `c.ListMemory(key, store, prefix, after, limit)` | Read and write [durable memory](../../docs/execution-primitives.md#durable-memory): keyed JSON state per scope that outlives runs, read and written once per entry; a failed `ExpectedRevision` returns `Written: false`. `client.GetMemory`/`ListMemory`/`PutMemory`/`DeleteMemory` use it from outside a run. |
| `c.RateLimit(key, limiter, opts)`, `c.SettleRateLimit(key, used)` | Take units from a [shared rate limiter](../../docs/execution-primitives.md#shared-rate-limits) before a call (waiting in the worker up to `opts.Wait`, then pausing the step), and settle the units actually used. |
| `loom.Map(c, key, effect, items, fn, loom.MapOptions{Concurrency: n})`, `loom.Parallel`, `c.FanOut(key, name, inputs)` | Many journaled calls at once, bounded and replayed per item; one child run per input, joined ([parallel calls](../../docs/execution-primitives.md#parallel-calls-in-code)). |
| `c.Wait(key, signal, timeout, loom.WaitOptions{Schema: s})` | `(value, true)`, or `(nil, false)` on timeout; with a `Schema`, Loom refuses signals that do not satisfy it ([schemas](../../docs/execution-primitives.md#signal-and-message-schemas)). |
| `c.Respond(key, value)` | Answers the [request](../../docs/execution-primitives.md#synchronous-requests) that resumed the wait recorded under `key`. |
| `c.WaitAny(key, timeout, loom.Branch{Name: "reply", Message: true}, loom.Branch{Name: "ok", Signal: "approved"}, ...)` | The first of up to 8 signals, messages or events, or `Name: "timeout"` ([first of several](../../docs/execution-primitives.md#waiting-for-the-first-of-several-things)). |
| `c.WaitForEvent(key, type, timeout, loom.Equals(path, v)...)` | The next matching published event, or nil on timeout. |
| `c.Score(key, name, value, comment)` | [Scores this run's result](../../docs/execution-primitives.md#run-scores) once; `client.ScoreRun` and `client.ScoreSummary` from outside |
| `c.Receive(key, timeout)` | The next message sent to the run's inbox, or nil; a zero timeout never waits. |
| `NewWorkflow(name, version)` | Build the workflow-v1 definition in code and `Save(dir)` it for the host or dev server ([definitions in code](../../docs/authoring.md#definitions-in-code)). |
| `Replay(ctx, client, runID, stepID, handler, codec)` | Replay a recorded step against the handler's current code, with no effects ([checking a change](../../docs/worker-versioning.md#checking-a-change-against-recorded-runs)). |
| `StepOptions{Retry: &RetryPolicy{MaxAttempts: n}}` | Runs the call again after it returns an error, by its own policy, without failing the attempt ([per-call retries](../../docs/execution-primitives.md#per-call-retries)). |
| `StepOptions{OutputSchema: schema}` | Checks the call's completed result against a schema; a mismatch is recorded as the call's failure ([output validation](../../docs/execution-primitives.md#output-validation)). |
| `c.Ask(key, question, answerSchema, timeout)` | Ask a person and wait for the answer: `(answer, answered, err)` ([asking a person](../../docs/execution-primitives.md#asking-a-person-from-agent-code)). |
| `c.Patched(changeID)` | Whether this step runs code patched under `changeID`: false for a run that went past that point on older code ([changing code in flight](../../docs/worker-versioning.md#changing-code-while-runs-are-in-flight)). |
| `c.CreateWaitpoint(key, signal)` | A token and URL that deliver `signal` once, without a credential. |
| `c.Spawn(key, name, input)`, `c.Join(key, spawnKeys...)` | Child runs and their outcomes. `c.SpawnDetached` starts a [detached run](../../docs/execution-primitives.md#runtime-children-and-detached-runs) that outlives this one. |
| `c.ContinueAs(input)` | Starts the successor run; return its error from the handler. |
| `c.SetMetadata(key, value)`, `c.UpdateMetadata(updates...)` | Update the run's metadata that clients read with the run; last write wins, not journaled. |
| `c.Emit(channel, data)`, `c.Log(level, msg, fields)` | Append to the run's output stream. |

The pausing calls return a `*loom.Yield` the first time. Return it from the
handler; the attempt ends as yielded and Loom resumes the step on a new attempt,
which replays the journal up to that point. A handler that drops the error still
ends the attempt as yielded.

The handler returns a JSON value (or `loom.Result{Output, ReceiptRef}`) to
complete, or a `*loom.Failed{Output, Retryable, RetryAfter}` for a definite
failure. Any other error, or a panic, is reported as uncertain with reason
`executor_failed`: for a journaled operation whose open entries are all safe to
repeat, Loom then starts a new attempt at once. `c.Context()` is cancelled when Loom
requests cancellation or the lease is lost. While the lease holds, the worker keeps
trying to reach a server that is restarting, so a call that finished meanwhile is recorded.

`Worker.Codec` (`loom.NewAESGCM(keys, current)`) encrypts what goes to Loom and
decrypts what the handler reads; see [payload encryption](../../docs/payload-encryption.md).
`&loom.OffloadingCodec{Store: loom.FileBlobStore{Dir: dir}, Inner: aes}` keeps values
over 16 KiB in your storage and sends Loom a reference
([large payloads](../../docs/payload-encryption.md#large-payloads)).

`c.OnQuery(name, func(args json.RawMessage) (any, error))` answers queries to the
running step from its live state; see [queries](../../docs/execution-primitives.md#queries).

`Worker.BuildID` reports this deployment's build. Runs pinned to a build are claimed
only by its workers; see [worker versioning](../../docs/worker-versioning.md).

`Worker.Hooks` (`OnStart`, `OnSuccess`, `OnFailure`, `OnWait`, `OnComplete`,
`Middleware`) run around every attempt, as in the JavaScript and Python SDKs.

## Run client

`Client` is also the application's run client, with typed calls:

```go
app := loom.NewClient("http://localhost:4000", "app")
id, err := app.Submit(ctx, loom.Submission{CommandID: "order-42", Workflow: "research",
	Version: "1", Input: map[string]any{"topic": "pricing"}, Tags: []string{"customer:acme"}})
_, err = app.Signal(ctx, id, "review", "approved", map[string]any{"by": "ana"}, "approve-42")
run, err := app.WaitFor(ctx, id) // until it finishes, or ctx ends
```

| Method | Does |
| --- | --- |
| `Submit`, `SubmitMany` | Start runs (`Submission` has tags, session, TTL, idempotency window and delayed start) |
| `GetRun`, `ListRuns(ListOptions)`, `WaitFor(ctx, id, statuses...)` | Read runs; `Run` has `Status()`, `ID()` and `Revision()` |
| `Events`, `Journal`, `Stream` | A run's events, a journaled step's entries, its output stream |
| `Signal`, `Cancel`, `Resume` | At the run's current revision, read again if the run moved on meanwhile |
| `Pause`, `Unpause`, `Rewind`, `Fork`, `Replay` | Control a run; `Fork` rewinds a run that is still active ([forking](../../docs/execution-primitives.md#forking-a-run-that-is-still-active)) |
| `Answer` | [Answer a question](../../docs/execution-primitives.md#asking-a-person-from-agent-code) a step asked |
| `RescheduleTimer` | [Move a sleeping or waiting step's timer](../../docs/execution-primitives.md#moving-a-steps-timer); the zero time wakes it now |
| `SetBreakpoints` | [Where the run pauses by itself](../../docs/execution-primitives.md#breakpoints); `Submission.Breakpoints` sets them from the start |
| `ResolveStep` | [Complete or skip a stuck step](../../docs/execution-primitives.md#completing-or-skipping-a-stuck-step) |
| `SendMessage`, `MessageWithStart`, `Query`, `SendRequest`, `UpdateMetadata` | Talk to a running run |
| `BulkSelect`, `BulkPreview`, `BulkResult` | Act on the runs a search selects |
| `CreateReadToken`, `CompleteWaitpoint`, `PublishEvent` | Browser tokens, waitpoints, events |
| `CreateSchedule`, `Schedules`, `GetSchedule`, `SetSchedule`, `TriggerSchedule`, `BackfillSchedule`, `ScheduleHistory`, `ScheduleResult`, `ScheduledRuns` | [Schedules](../../docs/scheduling.md) (new ones start paused) |
| `CreateEventTrigger`, `EventTriggers`, `GetEventTrigger`, `SetEventTrigger` | Runs started by published events, with filters and batching |

Set `Client.Codec` to encrypt the inputs and values these calls send and decrypt
the runs they read.

## Test

Package `testkit` runs a workflow against a local [dev
server](../../docs/getting-started.md#local-development-server) with your handlers,
in the test process: time is skipped while the run waits on time alone, calls can
be mocked by key, and the run comes back when it finishes or waits for someone
([test kit](../../docs/testing-failures.md#testing-workers-with-the-test-kit)):

```go
run, err := testkit.New("").Run(ctx, "research", "1", input,
	map[loom.Operation]loom.Handler{{Name: "agent.research", Version: "1"}: research},
	testkit.Mocks{"search": map[string]any{"hits": 3}})
```

```sh
go test ./...                         # unit tests against a fake server
python3 scripts/check_python_worker.py   # also runs them against a real Loom host
```
