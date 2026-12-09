// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"sort"
	"sync"
	"time"
)

// Handler runs one attempt. Return a JSON-encodable value (or a Result) to
// complete, a *Failed for a definite failure, and the error of Sleep, Wait,
// Receive or Join as is so the attempt yields. Any other error or a panic is
// reported as uncertain with reason executor_failed: for a journaled operation
// whose open entries are all safe to repeat, Loom then starts a new attempt.
type Handler func(c *Context) (any, error)

// Result completes the attempt with an explicit receipt reference.
type Result struct {
	Output     any
	ReceiptRef string
}

// Failed is a definite failure. Retryable false makes it final even under a step
// retry policy; RetryAfter asks Loom to wait at least that long before a retry.
// Returned from a call with its own Retry policy, RetryAfter sets that call's wait.
type Failed struct {
	Output     any
	Retryable  *bool
	RetryAfter time.Duration
}

func (f *Failed) Error() string { return fmt.Sprintf("loom: failed: %v", f.Output) }

// Operation names a registered operation version.
type Operation struct{ Name, Version string }

// Completion is the body an attempt reports: outcome, output and receipt.
type Completion map[string]any

// Outcome is "completed", "failed", "uncertain" or "yielded".
func (c Completion) Outcome() string { s, _ := c["outcome"].(string); return s }

// Hooks run around every attempt. A step that pauses resumes on a new attempt
// that starts with OnStart again. OnStart and Middleware fail the attempt like
// the handler when they return an error; errors and panics in the later hooks are
// logged only. OnFailure reports a failed or uncertain attempt, which may still
// be retried; a definition's on_failure handler covers a run that finally fails.
type Hooks struct {
	OnStart    func(c *Context) error
	OnSuccess  func(c *Context, output any)
	OnFailure  func(c *Context, completion Completion)
	OnWait     func(c *Context, completion Completion)
	OnComplete func(c *Context, completion Completion)
	// Middleware wraps OnStart and the handler, outermost first; call next.
	Middleware []func(c *Context, next func() (any, error)) (any, error)
}

// Worker runs handlers for claimed attempts against one Loom service. Use a
// worker credential.
type Worker struct {
	Client   *Client
	Handlers map[Operation]Handler
	// Name prefixes claim IDs (default "go"); Instance names this process for
	// sticky definitions (default Name); Labels match a step's placement.
	// BuildID names this deployment's build: runs pinned to a build are claimed
	// only by workers reporting it (worker versioning).
	Name        string
	Instance    string
	Labels      map[string]string
	BuildID     string
	Concurrency int           // attempts at once (default 1)
	Heartbeat   time.Duration // longest lease renewal interval (default 10 s); at most a third of the granted lease
	Hooks       Hooks
	Logger      *slog.Logger
	// Codec encrypts step values, outputs, child inputs and stream data sent to
	// Loom and decrypts what the handler reads (NewAESGCM).
	Codec Codec

	mu       sync.Mutex
	active   map[string]running
	querying bool
}

// Attempt is a discovered attempt.
type Attempt struct {
	WorkflowID       string `json:"workflow_id"`
	AttemptID        string `json:"attempt_id"`
	Operation        string `json:"operation"`
	OperationVersion string `json:"operation_version"`
}

func (w *Worker) defaults() {
	if w.Name == "" {
		w.Name = "go"
	}
	if w.Instance == "" {
		w.Instance = w.Name
	}
	if w.Concurrency < 1 {
		w.Concurrency = 1
	}
	if w.Heartbeat <= 0 {
		w.Heartbeat = 10 * time.Second
	}
	if w.Logger == nil {
		w.Logger = slog.Default()
	}
	if w.Labels == nil {
		w.Labels = map[string]string{}
	}
}

func (w *Worker) operations() []map[string]string {
	ops := make([]map[string]string, 0, len(w.Handlers))
	for op := range w.Handlers {
		ops = append(ops, map[string]string{"operation": op.Name, "version": op.Version})
	}
	sort.Slice(ops, func(i, j int) bool {
		return ops[i]["operation"]+"\x00"+ops[i]["version"] < ops[j]["operation"]+"\x00"+ops[j]["version"]
	})
	return ops
}

// Discover lists the attempts currently waiting for this worker's operations.
func (w *Worker) Discover(ctx context.Context) ([]Attempt, error) { return w.DiscoverWait(ctx, 0) }

// DiscoverWait is Discover that, when nothing is waiting, waits up to wait for an
// attempt to be queued; Loom answers the moment one is, so there is no polling
// delay. Cancelling ctx ends the wait.
func (w *Worker) DiscoverWait(ctx context.Context, wait time.Duration) ([]Attempt, error) {
	w.defaults()
	var all []Attempt
	after := ""
	for {
		body := map[string]any{"operations": w.operations(), "limit": 32, "labels": w.Labels,
			"worker_instance": w.Instance}
		if w.BuildID != "" {
			body["build_id"] = w.BuildID
		}
		if after != "" {
			body["after_id"] = after
		} else if wait > 0 {
			body["wait_ms"] = wait.Milliseconds()
		}
		var page struct {
			Attempts     []Attempt `json:"attempts"`
			ScanComplete *bool     `json:"scan_complete"`
			AfterID      string    `json:"after_id"`
		}
		if err := w.Client.Post(ctx, "/v1/worker/discover", body, &page); err != nil {
			return all, err
		}
		all = append(all, page.Attempts...)
		if page.ScanComplete == nil || *page.ScanComplete || page.AfterID == "" {
			return all, nil
		}
		after = page.AfterID
	}
}

// RunOnce handles every currently discoverable attempt, up to Concurrency at
// once; it returns how many ran.
func (w *Worker) RunOnce(ctx context.Context) (int, error) { return w.runOnce(ctx, 0) }

func (w *Worker) runOnce(ctx context.Context, wait time.Duration) (int, error) {
	attempts, err := w.DiscoverWait(ctx, wait)
	if err != nil {
		return 0, err
	}
	var (
		wg      sync.WaitGroup
		mu      sync.Mutex
		handled int
		slots   = make(chan struct{}, w.Concurrency)
	)
	for _, a := range attempts {
		slots <- struct{}{}
		wg.Add(1)
		go func(a Attempt) {
			defer func() { <-slots; wg.Done() }()
			ok, err := w.Handle(ctx, a)
			if err != nil {
				w.Logger.Warn("loom attempt failed to report", "attempt_id", a.AttemptID, "error", err)
			}
			if ok {
				mu.Lock()
				handled++
				mu.Unlock()
			}
		}(a)
	}
	wg.Wait()
	return handled, nil
}

// Run works until ctx is done. Idle discovery waits up to 5 s for new attempts,
// handed over as soon as they are queued; a server without waiting discovery is
// polled every poll (default 500 ms). Errors are logged and work continues.
func (w *Worker) Run(ctx context.Context, poll time.Duration) error {
	if poll <= 0 {
		poll = 500 * time.Millisecond
	}
	wait := 5 * time.Second
	for ctx.Err() == nil {
		n, err := w.runOnce(ctx, wait)
		if err != nil && ctx.Err() != nil {
			break
		}
		if err != nil && wait > 0 && ErrorStatus(err) == 422 {
			wait = 0 // An older server: poll instead.
			continue
		}
		if err != nil {
			w.Logger.Warn("loom discovery failed", "error", err)
		}
		if (n == 0 && wait == 0) || err != nil {
			select {
			case <-ctx.Done():
			case <-time.After(poll):
			}
		}
	}
	return ctx.Err()
}

// Handle claims, runs and completes one attempt. It returns false when another
// worker owns the attempt or no handler is registered for it.
func (w *Worker) Handle(ctx context.Context, a Attempt) (bool, error) {
	w.defaults()
	identity := map[string]string{"workflow_id": a.WorkflowID, "attempt_id": a.AttemptID,
		"claim_id": w.Name + "-" + a.AttemptID}
	claimBody := map[string]any{"labels": w.Labels, "worker_instance": w.Instance}
	if w.BuildID != "" {
		claimBody["build_id"] = w.BuildID
	}
	for k, v := range identity {
		claimBody[k] = v
	}
	var claim struct {
		Envelope rawJSON `json:"envelope"`
		LeaseMs  int64   `json:"lease_ms"`
	}
	asked := time.Now()
	if err := w.Client.Post(ctx, "/v1/worker/claim", claimBody, &claim); err != nil {
		if ErrorCode(err) != "" {
			w.Logger.Info("loom skipping attempt", "attempt_id", a.AttemptID, "code", ErrorCode(err))
			return false, nil
		}
		return false, err
	}
	if err := w.Client.Post(ctx, "/v1/worker/start", identity, nil); err != nil {
		if ErrorCode(err) != "" {
			return false, nil
		}
		return false, err
	}
	c, err := NewContext(ctx, w.Client, identity, []byte(claim.Envelope))
	if err != nil {
		return false, err
	}
	if err := c.UseCodec(w.Codec); err != nil {
		return false, err
	}
	handler, ok := w.Handlers[Operation{c.Envelope.Operation, c.Envelope.OperationVersion}]
	if !ok {
		return false, nil
	}
	c.leased(asked, claim.LeaseMs)
	w.track(a.AttemptID, identity, c)
	defer w.untrack(a.AttemptID)
	stop := make(chan struct{})
	go w.heartbeat(c, identity, stop, renewEvery(w.Heartbeat, claim.LeaseMs))
	completion := RunHandler(handler, c, w.Hooks, w.Logger)
	close(stop)
	body := map[string]any{}
	for k, v := range identity {
		body[k] = v
	}
	for k, v := range completion {
		body[k] = v
	}
	if c.Lost() {
		// Another attempt carries the step on; this one's report would be stale.
		w.Logger.Info("loom abandoning attempt: no longer this worker's", "attempt_id", a.AttemptID)
		return true, nil
	}
	return true, c.postWith(ctx, "/v1/worker/complete", body, nil)
}

type running struct {
	identity map[string]string
	ctx      *Context
}

// track registers a running attempt for queries and starts the query poller.
func (w *Worker) track(id string, identity map[string]string, c *Context) {
	w.mu.Lock()
	defer w.mu.Unlock()
	if w.active == nil {
		w.active = map[string]running{}
	}
	w.active[id] = running{identity, c}
	// Poll for queries only once the step registers a handler (OnQuery).
	c.mu.Lock()
	c.onQuery = w.startQueries
	c.mu.Unlock()
}

func (w *Worker) startQueries() {
	w.mu.Lock()
	defer w.mu.Unlock()
	if !w.querying {
		w.querying = true
		go w.pollQueries()
	}
}

func (w *Worker) untrack(id string) {
	w.mu.Lock()
	defer w.mu.Unlock()
	delete(w.active, id)
}

// pollQueries long-polls Loom for queries to the running attempts and answers each
// with the handler its step registered (OnQuery), until none run.
func (w *Worker) pollQueries() {
	for {
		w.mu.Lock()
		attempts := make([]map[string]string, 0, len(w.active))
		for _, r := range w.active {
			if r.ctx.answersQueries() {
				attempts = append(attempts, r.identity)
			}
		}
		if len(attempts) == 0 {
			w.querying = false
			w.mu.Unlock()
			return
		}
		w.mu.Unlock()
		var reply struct {
			Queries []struct {
				QueryID   string          `json:"query_id"`
				AttemptID string          `json:"attempt_id"`
				Name      string          `json:"name"`
				Args      json.RawMessage `json:"args"`
			} `json:"queries"`
		}
		err := w.Client.Post(context.Background(), "/v1/worker/queries",
			map[string]any{"attempts": attempts, "wait_ms": 5000}, &reply)
		if err != nil {
			if ErrorStatus(err) == 404 { // a server without queries
				w.mu.Lock()
				w.querying = false
				w.mu.Unlock()
				return
			}
			time.Sleep(time.Second)
			continue
		}
		for _, q := range reply.Queries {
			w.mu.Lock()
			r, ok := w.active[q.AttemptID]
			w.mu.Unlock()
			if !ok {
				continue
			}
			body := map[string]any{"query_id": q.QueryID}
			for k, v := range r.identity {
				body[k] = v
			}
			if h := r.ctx.queryHandler(q.Name); h == nil {
				body["error"] = "unknown_query"
			} else if result, err := answerQuery(r.ctx, h, q.Args); err != nil {
				w.Logger.Warn("loom query failed", "query", q.Name, "error", err)
				body["error"] = "query_failed"
			} else {
				body["result"] = result
			}
			if err := w.Client.Post(context.Background(), "/v1/worker/query_answer", body, nil); err != nil {
				w.Logger.Warn("loom query answer failed", "error", err)
			}
		}
	}
}

func answerQuery(c *Context, h QueryHandler, args json.RawMessage) (result any, err error) {
	defer func() {
		if p := recover(); p != nil {
			err = fmt.Errorf("query handler panicked: %v", p)
		}
	}()
	if c.codec != nil && len(args) > 0 {
		if args, err = c.codec.Decode(args); err != nil {
			return nil, err
		}
	}
	if result, err = h(args); err != nil {
		return nil, err
	}
	if c.codec != nil {
		return c.codec.Encode(result)
	}
	return result, nil
}

// renewEvery is the configured interval, but at least three renewals per granted
// lease.
func renewEvery(heartbeat time.Duration, leaseMs int64) time.Duration {
	if leaseMs <= 0 {
		return heartbeat
	}
	every := time.Duration(leaseMs) * time.Millisecond / 3
	if every > heartbeat {
		every = heartbeat
	}
	if every < 250*time.Millisecond {
		every = 250 * time.Millisecond
	}
	return every
}

func (w *Worker) heartbeat(c *Context, identity map[string]string, stop chan struct{}, every time.Duration) {
	sequence, wait := 1, every
	for {
		select {
		case <-stop:
			return
		case <-time.After(wait):
		}
		asked := time.Now()
		body := map[string]any{"sequence": sequence}
		for k, v := range identity {
			body[k] = v
		}
		var r struct {
			CancelRequested bool  `json:"cancel_requested"`
			LeaseMs         int64 `json:"lease_ms"`
		}
		if err := w.Client.Post(c.ctx, "/v1/worker/heartbeat", body, &r); err != nil {
			select {
			case <-stop: // The attempt is being reported, or was.
				return
			default:
			}
			if unreachable(err) && c.holdsLease() {
				wait = 200 * time.Millisecond // The same renewal again, while the lease holds.
				continue
			}
			w.Logger.Warn("loom heartbeat failed", "attempt_id", identity["attempt_id"], "error", err)
			if lostCode(ErrorCode(err)) {
				c.lost.Store(true)
			}
			c.cancel(errors.New("lease_lost"))
			return
		}
		sequence, wait = sequence+1, every
		if r.CancelRequested {
			c.cancel(errors.New("cancel_requested"))
		} else {
			c.leased(asked, r.LeaseMs)
		}
	}
}

// RunHandler runs a handler for one attempt with hooks and maps its result to a
// completion body. A nil logger uses slog.Default.
func RunHandler(handler Handler, c *Context, hooks Hooks, logger *slog.Logger) Completion {
	if logger == nil {
		logger = slog.Default()
	}
	run := func() (any, error) {
		if hooks.OnStart != nil {
			if err := hooks.OnStart(c); err != nil {
				return nil, err
			}
		}
		return handler(c)
	}
	for i := len(hooks.Middleware) - 1; i >= 0; i-- {
		middleware, next := hooks.Middleware[i], run
		run = func() (any, error) { return middleware(c, next) }
	}
	completion := settle(run, c, logger)
	user := completion[userOutput] == true
	delete(completion, userOutput)
	func() {
		defer func() {
			if p := recover(); p != nil {
				logger.Warn("loom lifecycle hook panicked", "attempt_id", c.AttemptID(), "panic", p)
			}
		}()
		switch completion.Outcome() {
		case "completed":
			if hooks.OnSuccess != nil {
				hooks.OnSuccess(c, completion["output"])
			}
		case "yielded":
			if hooks.OnWait != nil {
				hooks.OnWait(c, completion)
			}
		default:
			if hooks.OnFailure != nil {
				hooks.OnFailure(c, completion)
			}
		}
		if hooks.OnComplete != nil {
			hooks.OnComplete(c, completion)
		}
	}()
	// Encrypt what the handler returned; Loom's own reasons stay readable to it.
	if user && c.codec != nil {
		encoded, err := c.codec.Encode(completion["output"])
		if err != nil {
			logger.Error("loom output encryption failed", "attempt_id", c.AttemptID(), "error", err)
			return Completion{"outcome": "uncertain", "output": map[string]any{"reason": "executor_failed"},
				"receipt_ref": "loom-go:" + c.AttemptID()}
		}
		completion["output"] = encoded
	}
	return completion
}

// userOutput marks a completion whose output the handler produced.
const userOutput = "\x00user"

func settle(run func() (any, error), c *Context, logger *slog.Logger) (completion Completion) {
	receipt := "loom-go:" + c.AttemptID()
	defer func() {
		if p := recover(); p != nil {
			logger.Error("loom handler panicked", "attempt_id", c.AttemptID(), "panic", p)
			completion = Completion{"outcome": "uncertain", "output": map[string]any{"reason": "executor_failed"},
				"receipt_ref": receipt}
		}
	}()
	value, err := run()
	var (
		yield      *Yield
		continued  *ContinueAsNew
		unresolved *UnresolvedEffect
		unsure     *EffectUncertain
		failed     *Failed
	)
	switch {
	case errors.As(err, &yield) || c.Yielded() != "":
		key := c.Yielded()
		if key == "" {
			key = yield.Key
		}
		return Completion{"outcome": "yielded", "output": nil, "receipt_ref": "loom:yield:" + key}
	case errors.As(err, &continued):
		return Completion{"outcome": "completed", "output": map[string]any{"continued_as": continued.WorkflowID},
			"receipt_ref": "loom:continue:" + continued.WorkflowID}
	case errors.As(err, &unsure):
		// The code did not handle a call that may have taken effect: a definite,
		// non-retryable failure; another attempt would meet the same uncertainty.
		output := map[string]any{}
		_ = json.Unmarshal(unsure.Result, &output)
		output["key"] = unsure.Key
		return Completion{"outcome": "failed", "output": output, "receipt_ref": receipt, "retryable": false}
	case errors.As(err, &unresolved):
		return Completion{"outcome": "uncertain", "output": map[string]any{"reason": "unresolved_effect",
			"key": unresolved.Key}, "receipt_ref": receipt}
	case errors.As(err, &failed):
		body := Completion{"outcome": "failed", "output": failed.Output, "receipt_ref": receipt, userOutput: true}
		if failed.Retryable != nil {
			body["retryable"] = *failed.Retryable
		}
		if failed.RetryAfter > 0 {
			body["retry_after_ms"] = retryAfterMs(failed.RetryAfter)
		}
		return body
	case err != nil:
		logger.Error("loom handler failed", "attempt_id", c.AttemptID(), "error", err)
		return Completion{"outcome": "uncertain", "output": map[string]any{"reason": "executor_failed"},
			"receipt_ref": receipt}
	}
	if r, ok := value.(Result); ok {
		if r.ReceiptRef != "" {
			receipt = r.ReceiptRef
		}
		return Completion{"outcome": "completed", "output": r.Output, "receipt_ref": receipt, userOutput: true}
	}
	return Completion{"outcome": "completed", "output": value, "receipt_ref": receipt, userOutput: true}
}

// rawJSON keeps a JSON value undecoded.
type rawJSON []byte

func (r *rawJSON) UnmarshalJSON(b []byte) error { *r = append((*r)[:0], b...); return nil }
