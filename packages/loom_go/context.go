// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net/http"
	"net/url"
	"strconv"
	"sync"
	"sync/atomic"
	"time"
)

// Effect is a journal entry's effect; Loom decides recovery of an entry a lost
// worker left open from it and the operation's recovery policy.
type Effect string

const (
	// ReadOnly entries run again on a new attempt.
	ReadOnly Effect = "read_only"
	// Billable entries cost money; by default they run again within budget.
	Billable Effect = "billable"
	// IdempotentMutation entries are safe to repeat with the same idempotency key.
	IdempotentMutation Effect = "idempotent_mutation"
	// UncertainMutation entries suspend the run when left open, unless reconciled.
	UncertainMutation Effect = "uncertain_mutation"
)

// Yield ends the attempt: Sleep, Wait, Receive and Join return it the first time.
// Return it from the handler; Loom resumes the step with a new attempt later.
type Yield struct{ Key string }

func (y *Yield) Error() string { return "loom: attempt yields at " + y.Key }

// IsYield reports whether err is (or wraps) a Yield.
func IsYield(err error) bool {
	var y *Yield
	return errors.As(err, &y)
}

// UnresolvedEffect is an uncertain effect a lost attempt left open that the step's
// reconcile check could not settle. The attempt ends uncertain.
type UnresolvedEffect struct{ Key string }

func (u *UnresolvedEffect) Error() string { return "loom: unresolved effect at " + u.Key }

// ContinueAsNew ends the handler after ContinueAs started the successor run.
type ContinueAsNew struct{ WorkflowID string }

func (c *ContinueAsNew) Error() string { return "loom: continued as " + c.WorkflowID }

// StepFailure, returned from a Step function, records a definite failure: the
// step then returns a *StepError now and on every later attempt.
type StepFailure struct{ Result any }

func (f *StepFailure) Error() string { return fmt.Sprintf("loom: step failure %v", f.Result) }

// StepError is a journaled step that recorded a failure.
type StepError struct {
	Key    string
	Result json.RawMessage
}

func (e *StepError) Error() string { return fmt.Sprintf("loom: step %s failed: %s", e.Key, e.Result) }

// EffectUncertain is a call that may or may not have taken effect: a lost attempt
// left it open and its reconcile check could not tell. Loom never repeats it on
// its own; it records the call as uncertain and returns this now and on every
// later attempt, so the code decides: look the effect up, ask the user, or repeat
// it under a new key. Result is {"reason": "outcome_unknown", "idempotency_key"}.
// Unhandled, it fails the step (not retryable). Returned when the operation's
// on_unresolved is surface, the default. errors.As also matches it as *StepError.
type EffectUncertain struct {
	StepError
	IdempotencyKey string
}

func (e *EffectUncertain) Error() string {
	return "loom: step " + e.Key + " may or may not have taken effect"
}

func (e *EffectUncertain) Unwrap() error { return &e.StepError }

func uncertain(key string, result json.RawMessage) *EffectUncertain {
	var body struct {
		IdempotencyKey string `json:"idempotency_key"`
	}
	_ = json.Unmarshal(result, &body)
	return &EffectUncertain{StepError: StepError{Key: key, Result: result}, IdempotencyKey: body.IdempotencyKey}
}

// Context is one claimed attempt, passed to the handler.
type Context struct {
	client   *Client
	identity map[string]string
	Envelope Envelope

	ctx     context.Context
	cancel  context.CancelCauseFunc
	mu      sync.Mutex
	yielded string
	codec   Codec
	queries map[string]QueryHandler
	// onQuery is set by the Worker: it starts the query poller.
	onQuery func()
	// lost: Loom said this attempt is no longer this worker's (its lease expired,
	// or it was replaced), so the worker abandons it without reporting.
	lost atomic.Bool
	// leaseUntil (Unix nanoseconds) is until when this attempt is surely still this
	// worker's. The Worker sets it; requests keep trying to reach a restarting Loom
	// until then.
	leaseUntil atomic.Int64
	// intercept, when set (InterceptCalls), runs every Step call of the attempt.
	intercept func(key string, call func() (any, error)) (any, error)
}

// InterceptCalls routes every Step call of this attempt that is about to run
// through f, which may run it (call) or answer in its place. The answer is
// journaled like the call's own. For test kits: set it from Hooks.Middleware.
func (c *Context) InterceptCalls(f func(key string, call func() (any, error)) (any, error)) {
	c.intercept = f
}

func callStep[T any](c *Context, key string, fn func(StepInfo) (T, error), info StepInfo) (T, error) {
	if c.intercept == nil {
		return fn(info)
	}
	var zero T
	out, err := c.intercept(key, func() (any, error) { return fn(info) })
	if err != nil {
		return zero, err
	}
	if v, ok := out.(T); ok {
		return v, nil
	}
	return roundTrip[T](out)
}

// Lost reports whether Loom said this attempt is no longer this worker's.
func (c *Context) Lost() bool { return c.lost.Load() }

// post sends a worker request for this attempt and notes when Loom answers that
// the attempt is lost (lease_expired, attempt_not_running).
func (c *Context) post(path string, body, out any) error {
	return c.postWith(c.ctx, path, body, out)
}

func (c *Context) postWith(ctx context.Context, path string, body, out any) error {
	err := c.client.Post(ctx, path, body, out)
	for unreachable(err) && ctx.Err() == nil && c.holdsLease() {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(200 * time.Millisecond):
		}
		err = c.client.Post(ctx, path, body, out)
	}
	if lostCode(ErrorCode(err)) {
		c.lost.Store(true)
		c.cancel(errors.New("lease_lost"))
	}
	return err
}

func (c *Context) holdsLease() bool { return time.Now().UnixNano() < c.leaseUntil.Load() }

func (c *Context) leased(asked time.Time, leaseMs int64) {
	if leaseMs <= 0 {
		leaseMs = 30_000
	}
	c.leaseUntil.Store(asked.Add(time.Duration(leaseMs) * time.Millisecond).UnixNano())
}

// unreachable: Loom did not answer, or something before it did; it may be restarting.
func unreachable(err error) bool {
	var answered *Error
	if errors.As(err, &answered) {
		return answered.Status == 502 || answered.Status == 503 || answered.Status == 504
	}
	return errors.Is(err, errNoReply)
}

func lostCode(code string) bool { return code == "lease_expired" || code == "attempt_not_running" }

// QueryHandler answers a query from the step's live state; args is the caller's
// JSON. It runs on the worker's query goroutine, so guard shared state.
type QueryHandler func(args json.RawMessage) (any, error)

// OnQuery answers queries named name while this attempt runs. Callers ask with
// POST /v1/runs/{id}/queries; nothing is recorded. Only remote workers answer
// queries (not push functions).
func (c *Context) OnQuery(name string, fn QueryHandler) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.queries == nil {
		c.queries = map[string]QueryHandler{}
	}
	c.queries[name] = fn
	if c.onQuery != nil {
		go c.onQuery()
	}
}

func (c *Context) answersQueries() bool {
	c.mu.Lock()
	defer c.mu.Unlock()
	return len(c.queries) > 0
}

func (c *Context) queryHandler(name string) QueryHandler {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.queries[name]
}

// UseCodec sets payload encryption for this attempt and decrypts its input (the
// Worker does this when its Codec is set).
func (c *Context) UseCodec(codec Codec) error {
	if codec == nil {
		return nil
	}
	c.codec = codec
	input, err := codec.Decode(c.Envelope.Input)
	if err == nil {
		c.Envelope.Input = input
	}
	return err
}

func (c *Context) encode(v any) (any, error) {
	if c.codec == nil {
		return v, nil
	}
	return c.codec.Encode(v)
}

func (c *Context) decode(raw json.RawMessage) (json.RawMessage, error) {
	if c.codec == nil {
		return raw, nil
	}
	return c.codec.Decode(raw)
}

// Envelope is the claimed attempt's work: operation, generation and input.
type Envelope struct {
	Operation        string          `json:"operation"`
	OperationVersion string          `json:"operation_version"`
	Generation       int             `json:"generation"`
	Input            json.RawMessage `json:"input"`
	// Schedule is the schedule slot this run serves, or nil.
	Schedule *ScheduleSlot   `json:"schedule,omitempty"`
	Raw      json.RawMessage `json:"-"`
}

// ScheduleSlot names the schedule occurrence a run serves; Kind is "scheduled",
// "manual" or "backfill", and ScheduledForUnixMs is zero for a manual run.
type ScheduleSlot struct {
	ScheduleID         string `json:"schedule_id"`
	OccurrenceID       string `json:"occurrence_id"`
	Kind               string `json:"kind"`
	ScheduledForUnixMs int64  `json:"scheduled_for_unix_ms"`
}

// NewContext builds a context for one attempt (the Worker does this).
func NewContext(parent context.Context, client *Client, identity map[string]string, envelope json.RawMessage) (*Context, error) {
	var env Envelope
	if err := json.Unmarshal(envelope, &env); err != nil {
		return nil, err
	}
	env.Raw = envelope
	ctx, cancel := context.WithCancelCause(parent)
	return &Context{client: client, identity: identity, Envelope: env, ctx: ctx, cancel: cancel}, nil
}

// Context is cancelled when Loom requests cancellation or the lease is lost;
// pass it to calls that should stop then.
func (c *Context) Context() context.Context { return c.ctx }

// AttemptID is this attempt's ID; WorkflowID its run.
func (c *Context) AttemptID() string  { return c.identity["attempt_id"] }
func (c *Context) WorkflowID() string { return c.identity["workflow_id"] }

// Generation counts attempts of this step, from 1.
func (c *Context) Generation() int { return c.Envelope.Generation }

// WorkflowInput decodes the run input into out.
func (c *Context) WorkflowInput(out any) error {
	var input struct {
		Workflow json.RawMessage `json:"workflow"`
	}
	if err := json.Unmarshal(c.Envelope.Input, &input); err != nil {
		return err
	}
	if len(input.Workflow) == 0 {
		return nil
	}
	return json.Unmarshal(input.Workflow, out)
}

// Yielded is the key the attempt paused at, or "".
func (c *Context) Yielded() string {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.yielded
}

type reply struct {
	State          string          `json:"state"`
	Result         json.RawMessage `json:"result"`
	IdempotencyKey string          `json:"idempotency_key"`
	WaitOutcome    string          `json:"wait_outcome"`
	OnUnresolved   string          `json:"on_unresolved"`
	RetryAfterMs   int64           `json:"retry_after_ms"`
}

func (c *Context) begin(fields map[string]any) (*reply, error) {
	if key := c.Yielded(); key != "" {
		return nil, &Yield{Key: key}
	}
	body := map[string]any{}
	for k, v := range c.identity {
		body[k] = v
	}
	for k, v := range fields {
		body[k] = v
	}
	if input, ok := fields["input"]; ok {
		encoded, err := c.encode(input)
		if err != nil {
			return nil, err
		}
		body["input"] = encoded
	}
	var r reply
	if err := c.post("/v1/worker/journal_begin", body, &r); err != nil {
		return nil, err
	}
	result, err := c.decode(r.Result)
	r.Result = result
	return &r, err
}

// commit records the call's outcome and returns the result as Loom recorded it,
// which is what a later attempt reads back, so the first run and a replay decode
// the same JSON (an int in a map[string]any is a float64 both times). A server
// before 0.5 does not send it back; then it is the value given, as JSON.
func (c *Context) commit(key, outcome string, result any) (json.RawMessage, error) {
	encoded, err := c.encode(result)
	if err != nil {
		return nil, err
	}
	body := map[string]any{"key": key, "outcome": outcome, "result": encoded}
	for k, v := range c.identity {
		body[k] = v
	}
	var r struct {
		State  string          `json:"state"`
		Result json.RawMessage `json:"result"`
	}
	if err := c.post("/v1/worker/journal_commit", body, &r); err != nil {
		return nil, err
	}
	var recorded json.RawMessage
	if len(r.Result) > 0 {
		if recorded, err = c.decode(r.Result); err != nil {
			return nil, err
		}
	} else if recorded, err = json.Marshal(result); err != nil {
		return nil, err
	}
	// A completed result the call's OutputSchema refused is recorded as its failure.
	if outcome == "completed" && r.State == "failed" {
		return nil, &StepError{Key: key, Result: recorded}
	}
	return recorded, nil
}

func (c *Context) pause(fields map[string]any) (*reply, error) {
	r, err := c.begin(fields)
	if err != nil {
		return nil, err
	}
	if r.State == "yield" {
		key := fields["key"].(string)
		c.mu.Lock()
		c.yielded = key
		c.mu.Unlock()
		return nil, &Yield{Key: key}
	}
	return r, nil
}

// StepInfo is passed to a Step function.
type StepInfo struct {
	// IdempotencyKey is the same on every attempt of this entry; pass it to APIs
	// that deduplicate.
	IdempotencyKey string
}

// Settlement is a reconcile check's answer for an effect a lost attempt left open:
// Outcome "completed" or "failed" with Result, or "not_started" to run it now.
type Settlement struct {
	Outcome string
	Result  any
}

// StepOptions are optional Step settings.
type StepOptions struct {
	// Input is recorded with the entry; a later attempt with different input under
	// the same key fails with journal_divergence.
	Input any
	// Reconcile settles an uncertain effect a lost attempt left open (with recovery
	// uncertain: reconcile); nil means it cannot tell.
	Reconcile func(idempotencyKey string) (*Settlement, error)
	// Cache reuses a result any run in the same scope recorded for the same input
	// within TTL (1 s to 30 days) without running fn, and stores this one: for
	// ReadOnly and Billable calls, such as model calls with identical prompts.
	Cache *CacheOptions
	// OutputSchema (the input_schema subset of JSON Schema) checks the completed
	// result when it is recorded: one that does not satisfy it is recorded as the
	// call's failure and Step returns a *StepError with reason
	// "output_schema_mismatch"; a later attempt runs the call again.
	OutputSchema map[string]any
	// CircuitBreaker guards the call with the instance's circuit breaker of this
	// name: while it is open fn does not run. Step waits in the worker up to Wait
	// (default 10 s, at most 60 s) for it to let the call through; a longer wait
	// pauses the step (like Sleep), and it resumes and asks again. An error other
	// than *StepFailure from fn counts as a failure of the dependency.
	CircuitBreaker string
	// Wait bounds the in-worker wait for an open CircuitBreaker or a Retry
	// backoff; nil means 10 s.
	Wait *time.Duration
	// Retry gives the call its own retries: when fn returns an error other than
	// *StepFailure, Loom lets it run again (see RetryPolicy). Not for
	// UncertainMutation.
	Retry *RetryPolicy
	// Compensate registers this call's undo (a saga step): if the run ends failed,
	// cancelled or rejected after the call completed (or with its outcome
	// uncertain), a compensation run calls that operation, newest undo first, with
	// step input {workflow_id, step_id, call, status, input, output, run_input}.
	Compensate *Compensation
}

// RetryPolicy: up to MaxAttempts (2 to 100) tries in all, InitialDelay (zero: 1 s)
// apart and then BackoffFactor (default 2) times longer each time, at most
// MaxDelay (default 60 s). Waits up to StepOptions.Wait happen in the worker;
// longer ones pause the step (Step returns a *Yield). The step's other calls are
// not repeated and its attempts are not used up. When no tries are left the call
// is recorded failed and Step returns a *StepError with reason
// "retries_exhausted", "tries" and "error" ({"type", "message"}).
//
// The wait is never shorter than the RetryAfter of a *Failed the call returns:
// return &Failed{Output: err.Error(), RetryAfter: loom.RetryAfter(resp.Header)}
// respects a provider's "try again in N seconds".
type RetryPolicy struct {
	MaxAttempts   int
	InitialDelay  time.Duration
	BackoffFactor int
	MaxDelay      time.Duration
}

// RetryAfter reads how long an HTTP response asks to wait before another request
// (its Retry-After header, in seconds or as a date); zero when it does not say.
func RetryAfter(h http.Header) time.Duration {
	if ms, err := strconv.ParseFloat(h.Get("Retry-After-Ms"), 64); err == nil {
		return boundedWait(ms)
	}
	value := h.Get("Retry-After")
	if s, err := strconv.ParseFloat(value, 64); err == nil {
		return boundedWait(s * 1000)
	}
	if at, err := http.ParseTime(value); err == nil {
		return boundedWait(float64(time.Until(at).Milliseconds()))
	}
	return 0
}

const maxRetryAfter = 24 * time.Hour

func boundedWait(ms float64) time.Duration {
	if !(ms > 0) {
		return 0
	}
	return time.Duration(math.Min(ms, float64(maxRetryAfter.Milliseconds())) * float64(time.Millisecond))
}

// retryAfterMs rounds up, so a short wait is not sent as none.
func retryAfterMs(d time.Duration) int64 {
	return int64((min(d, maxRetryAfter) + time.Millisecond - 1) / time.Millisecond)
}

// retry reports that the call failed: it waits out a short backoff here (nil),
// ends the attempt for a long one (*Yield), or returns the *StepError when no
// tries are left.
func (c *Context) retry(key string, failure error) error {
	message := failure.Error()
	if len(message) > 2000 {
		message = message[:2000]
	}
	encoded, err := c.encode(map[string]any{"type": fmt.Sprintf("%T", failure), "message": message})
	if err != nil {
		return err
	}
	body := map[string]any{"key": key, "outcome": "retry", "result": encoded}
	var failed *Failed
	if errors.As(failure, &failed) && failed.RetryAfter > 0 {
		body["retry_after_ms"] = retryAfterMs(failed.RetryAfter)
	}
	for k, v := range c.identity {
		body[k] = v
	}
	var r reply
	if err := c.post("/v1/worker/journal_commit", body, &r); err != nil {
		return err
	}
	switch r.State {
	case "retry":
		return c.delay(r.RetryAfterMs)
	case "yield":
		c.mu.Lock()
		c.yielded = key
		c.mu.Unlock()
		return &Yield{Key: key}
	default:
		result, err := c.decode(r.Result)
		if err != nil {
			return err
		}
		return &StepError{Key: key, Result: result}
	}
}

func (c *Context) delay(ms int64) error {
	select {
	case <-time.After(time.Duration(ms) * time.Millisecond):
		return nil
	case <-c.ctx.Done():
		return c.ctx.Err()
	}
}

// Compensation names the operation that undoes a call, and its input.
type Compensation struct {
	Operation string
	Version   string
	Input     any
}

// CacheOptions name a cross-run cache; Name defaults to the operation's.
type CacheOptions struct {
	TTL  time.Duration
	Name string
}

// Step runs fn once for this step under key, or returns its recorded result.
// Return a *StepFailure from fn to record a failure; any other error leaves the
// entry open and is returned, and Loom decides recovery from effect.
func Step[T any](c *Context, key string, effect Effect, fn func(StepInfo) (T, error), opts ...StepOptions) (T, error) {
	var o StepOptions
	if len(opts) > 0 {
		o = opts[0]
	}
	fields := map[string]any{"key": key, "effect": string(effect), "input": o.Input}
	if o.OutputSchema != nil {
		fields["output_schema"] = o.OutputSchema
	}
	if o.Cache != nil {
		cache := map[string]any{"ttl_ms": o.Cache.TTL.Milliseconds()}
		if o.Cache.Name != "" {
			cache["name"] = o.Cache.Name
		}
		fields["cache"] = cache
	}
	if o.Compensate != nil {
		fields["compensate"] = map[string]any{"operation": o.Compensate.Operation,
			"operation_version": o.Compensate.Version, "input": o.Compensate.Input}
	}
	if o.Retry != nil {
		retry := map[string]any{"max_attempts": o.Retry.MaxAttempts}
		if o.Retry.InitialDelay > 0 {
			retry["initial_delay_ms"] = o.Retry.InitialDelay.Milliseconds()
		}
		if o.Retry.BackoffFactor > 0 {
			retry["backoff_factor"] = o.Retry.BackoffFactor
		}
		if o.Retry.MaxDelay > 0 {
			retry["max_delay_ms"] = o.Retry.MaxDelay.Milliseconds()
		}
		fields["retry"] = retry
		wait := 10 * time.Second
		if o.Wait != nil {
			wait = *o.Wait
		}
		fields["wait_ms"] = min(wait, time.Minute).Milliseconds()
	}
	for {
		value, again, err := tryStep(c, key, fields, fn, o)
		if !again || err != nil {
			return value, err
		}
	}
}

// tryStep is one try of a call: again is true when it failed and its retry
// policy lets it run again now.
func tryStep[T any](c *Context, key string, fields map[string]any, fn func(StepInfo) (T, error), o StepOptions) (T, bool, error) {
	var zero T
	var r *reply
	var err error
	if o.CircuitBreaker != "" {
		r, err = c.guarded(fields, o.CircuitBreaker, o.Wait)
	} else {
		r, err = c.begin(fields)
	}
	// A call between tries whose backoff has not passed yet.
	for err == nil && r.State == "retry" {
		if err = c.delay(r.RetryAfterMs); err == nil {
			r, err = c.begin(fields)
		}
	}
	if err != nil {
		return zero, false, err
	}
	switch r.State {
	case "yield":
		// The run is paused: the call does not run and the attempt ends.
		c.mu.Lock()
		c.yielded = key
		c.mu.Unlock()
		return zero, false, &Yield{Key: key}
	case "completed":
		v, err := decode[T](r.Result)
		return v, false, err
	case "failed":
		return zero, false, &StepError{Key: key, Result: r.Result}
	case "uncertain":
		return zero, false, uncertain(key, r.Result)
	case "unknown":
		var s *Settlement
		if o.Reconcile != nil {
			if s, err = o.Reconcile(r.IdempotencyKey); err != nil {
				return zero, false, err
			}
		}
		switch {
		case s != nil && s.Outcome == "completed":
			raw, err := c.commit(key, "completed", s.Result)
			if err != nil {
				return zero, false, err
			}
			v, err := decode[T](raw)
			return v, false, err
		case s != nil && s.Outcome == "failed":
			raw, err := c.commit(key, "failed", s.Result)
			if err != nil {
				return zero, false, err
			}
			return zero, false, &StepError{Key: key, Result: raw}
		case (s == nil || s.Outcome != "not_started") && r.OnUnresolved == "surface":
			unknown := map[string]any{"reason": "outcome_unknown", "idempotency_key": r.IdempotencyKey}
			raw, err := c.commit(key, "uncertain", unknown)
			if err != nil {
				return zero, false, err
			}
			return zero, false, uncertain(key, raw)
		case s == nil || s.Outcome != "not_started":
			return zero, false, &UnresolvedEffect{Key: key}
		}
	}
	value, err := callStep(c, key, fn, StepInfo{IdempotencyKey: r.IdempotencyKey})
	var failure *StepFailure
	if errors.As(err, &failure) {
		raw, err := c.commit(key, "failed", failure.Result)
		if err != nil {
			return zero, false, err
		}
		return zero, false, &StepError{Key: key, Result: raw}
	}
	if err != nil {
		if o.Retry == nil || IsYield(err) || c.ctx.Err() != nil {
			return zero, false, err
		}
		return zero, true, c.retry(key, err)
	}
	raw, err := c.commit(key, "completed", value)
	if err != nil {
		return zero, false, err
	}
	v, err := decode[T](raw)
	return v, false, err
}

func decode[T any](raw json.RawMessage) (T, error) {
	var v T
	if len(raw) == 0 || string(raw) == "null" {
		return v, nil
	}
	err := json.Unmarshal(raw, &v)
	return v, err
}

func roundTrip[T any](value any) (T, error) {
	raw, err := json.Marshal(value)
	if err != nil {
		var zero T
		return zero, err
	}
	return decode[T](raw)
}

// RateLimitOptions tune RateLimit. Units defaults to 1 and Wait to 10 seconds
// (at most a minute); LimitKey selects the limiter's bucket (a user, an API key),
// and empty means the shared one.
type RateLimitOptions struct {
	Units    int
	LimitKey string
	Wait     *time.Duration
}

// RateLimitGrant is what a RateLimit took and what its bucket has left.
type RateLimitGrant struct {
	Units     int64 `json:"units"`
	Remaining int64 `json:"remaining"`
}

// RateLimit takes units from the instance's shared rate limiter before a call,
// such as a model request counted in tokens. If the units are not there it waits
// in the worker up to opts.Wait; a longer wait pauses the step without holding
// this worker (like Sleep, returning a *Yield), and the step resumes and asks
// again once they will have refilled. Later attempts get the recorded grant back
// without taking units again, so journal the guarded call after it.
// guarded begins a call held by an open circuit breaker: the reply "retry" waits
// here and asks again within wait; "yield" ends the attempt.
func (c *Context) guarded(fields map[string]any, breaker string, waitFor *time.Duration) (*reply, error) {
	wait := 10 * time.Second
	if waitFor != nil {
		wait = *waitFor
	}
	until := time.Now().Add(wait)
	for {
		left := min(time.Until(until), time.Minute)
		ask := map[string]any{"circuit_breaker": breaker, "wait_ms": max(int64(0), left.Milliseconds())}
		for k, v := range fields {
			ask[k] = v
		}
		r, err := c.pause(ask)
		if err != nil || r.State != "retry" {
			return r, err
		}
		select {
		case <-time.After(time.Duration(r.RetryAfterMs) * time.Millisecond):
		case <-c.ctx.Done():
			return nil, c.ctx.Err()
		}
	}
}

func (c *Context) RateLimit(key, limiter string, opts RateLimitOptions) (RateLimitGrant, error) {
	units := opts.Units
	if units == 0 {
		units = 1
	}
	wait := 10 * time.Second
	if opts.Wait != nil {
		wait = *opts.Wait
	}
	until := time.Now().Add(wait)
	for {
		left := min(time.Until(until), time.Minute)
		fields := map[string]any{"key": key, "kind": "rate_limit", "limiter": limiter, "units": units,
			"wait_ms": max(int64(0), left.Milliseconds())}
		if opts.LimitKey != "" {
			fields["limit_key"] = opts.LimitKey
		}
		r, err := c.pause(fields)
		if err != nil {
			return RateLimitGrant{}, err
		}
		if r.State != "retry" {
			return decode[RateLimitGrant](r.Result)
		}
		select {
		case <-time.After(time.Duration(r.RetryAfterMs) * time.Millisecond):
		case <-c.ctx.Done():
			return RateLimitGrant{}, c.ctx.Err()
		}
	}
}

// SettleRateLimit corrects the RateLimit recorded under acquiredKey by the units
// actually used (for example a response's total tokens after an estimate): the
// difference is refunded to its bucket or charged, once. It is recorded under
// acquiredKey + ":settle", so a later attempt does not settle again. It returns
// the difference.
func (c *Context) SettleRateLimit(acquiredKey string, usedUnits int) (int64, error) {
	r, err := c.begin(map[string]any{"key": acquiredKey + ":settle", "kind": "rate_limit_settle",
		"acquired_key": acquiredKey, "units": usedUnits})
	if err != nil {
		return 0, err
	}
	out, err := decode[struct {
		Delta int64 `json:"delta"`
	}](r.Result)
	return out.Delta, err
}

// Score scores this run's result once, recorded under key: name (such as
// "quality"), a number value and an optional comment.
func (c *Context) Score(key, name string, value float64, comment string) error {
	fields := map[string]any{"key": key, "kind": "score", "name": name, "value": value}
	if comment != "" {
		fields["comment"] = comment
	}
	_, err := c.begin(fields)
	return err
}

// Memory is one key of a durable memory store as journaled code sees it.
// Revision 0 means the key is absent (Value is then null).
type Memory struct {
	Value    json.RawMessage `json:"value"`
	Revision int64           `json:"revision"`
}

// MemoryWrite is the result of PutMemory or DeleteMemory: Written (or Deleted)
// is false when ExpectedRevision did not match, and Revision is then the key's
// current revision.
type MemoryWrite struct {
	Written  bool  `json:"written"`
	Deleted  bool  `json:"deleted"`
	Revision int64 `json:"revision"`
}

// MemoryOptions makes a write conditional: ExpectedRevision 0 means the key
// must not exist, N that its current revision is N.
type MemoryOptions struct {
	ExpectedRevision *int64
	// TTL lets a written key expire (at least a second); zero keeps it.
	TTL time.Duration
}

// MemoryEntry is one key of a durable memory store in a listing.
type MemoryEntry struct {
	Key             string          `json:"key"`
	Value           json.RawMessage `json:"value"`
	Revision        int64           `json:"revision"`
	UpdatedAtUnixMs int64           `json:"updated_at_unix_ms"`
	ExpiresAtUnixMs *int64          `json:"expires_at_unix_ms"`
	// ValueOmitted: the value is too large for a listing recorded in a step
	// (Value is null); read it with GetMemory.
	ValueOmitted bool `json:"value_omitted,omitempty"`
}

// MemoryPage is one page of a listing; Next continues it (nil at the end).
type MemoryPage struct {
	Entries []MemoryEntry `json:"entries"`
	Next    *string       `json:"next"`
}

// ListMemory lists keys of the durable memory store that start with prefix,
// after the after cursor, at most limit (20 when 0, up to 100), with values
// within 64 KiB, recorded under key.
func (c *Context) ListMemory(key, store, prefix, after string, limit int) (MemoryPage, error) {
	if limit <= 0 {
		limit = 20
	}
	r, err := c.begin(map[string]any{"key": key, "kind": "memory_list", "store": store, "prefix": prefix,
		"after": after, "limit": limit})
	if err != nil {
		return MemoryPage{}, err
	}
	return decode[MemoryPage](r.Result)
}

// GetMemory reads memoryKey of the durable memory store (keyed JSON state in
// the run's scope that outlives runs), recorded under key: later attempts get
// the same answer.
func (c *Context) GetMemory(key, store, memoryKey string) (Memory, error) {
	r, err := c.begin(map[string]any{"key": key, "kind": "memory_get", "store": store, "memory_key": memoryKey})
	if err != nil {
		return Memory{}, err
	}
	return decode[Memory](r.Result)
}

// PutMemory writes value to memoryKey of the durable memory store, once: a
// later attempt gets the recorded result instead of writing again. A failed
// ExpectedRevision is not an error but Written false.
func (c *Context) PutMemory(key, store, memoryKey string, value any, opts *MemoryOptions) (MemoryWrite, error) {
	encoded, err := c.encode(value)
	if err != nil {
		return MemoryWrite{}, err
	}
	fields := map[string]any{"key": key, "kind": "memory_put", "store": store, "memory_key": memoryKey, "value": encoded}
	if opts != nil && opts.ExpectedRevision != nil {
		fields["expected_revision"] = *opts.ExpectedRevision
	}
	if opts != nil && opts.TTL > 0 {
		fields["ttl_ms"] = opts.TTL.Milliseconds()
	}
	r, err := c.begin(fields)
	if err != nil {
		return MemoryWrite{}, err
	}
	return decode[MemoryWrite](r.Result)
}

// DeleteMemory deletes memoryKey of the durable memory store, once.
func (c *Context) DeleteMemory(key, store, memoryKey string, opts *MemoryOptions) (MemoryWrite, error) {
	fields := map[string]any{"key": key, "kind": "memory_delete", "store": store, "memory_key": memoryKey}
	if opts != nil && opts.ExpectedRevision != nil {
		fields["expected_revision"] = *opts.ExpectedRevision
	}
	r, err := c.begin(fields)
	if err != nil {
		return MemoryWrite{}, err
	}
	return decode[MemoryWrite](r.Result)
}

// ErrMemoryUpdateConflict is returned by UpdateMemory when the key kept
// changing for every try.
var ErrMemoryUpdateConflict = errors.New("loom: memory_update_conflict")

// UpdateMemory reads, modifies and writes memoryKey of the durable memory store:
// fn gets the current value (null when absent) and returns the new one, written
// only if nothing else wrote the key in between; otherwise it reads again and
// calls fn again, up to maxTries (10 when 0). Entries are recorded under
// key+":get:<n>" and key+":put:<n>", so fn must be deterministic.
func (c *Context) UpdateMemory(key, store, memoryKey string, fn func(json.RawMessage) (any, error), maxTries int) (Memory, error) {
	if maxTries <= 0 {
		maxTries = 10
	}
	for n := 0; n < maxTries; n++ {
		current, err := c.GetMemory(fmt.Sprintf("%s:get:%d", key, n), store, memoryKey)
		if err != nil {
			return Memory{}, err
		}
		next, err := fn(current.Value)
		if err != nil {
			return Memory{}, err
		}
		rev := current.Revision
		put, err := c.PutMemory(fmt.Sprintf("%s:put:%d", key, n), store, memoryKey, next, &MemoryOptions{ExpectedRevision: &rev})
		if err != nil {
			return Memory{}, err
		}
		if put.Written {
			raw, err := json.Marshal(next)
			return Memory{Value: raw, Revision: put.Revision}, err
		}
	}
	return Memory{}, ErrMemoryUpdateConflict
}

// Sleep pauses the step for d without holding this worker.
func (c *Context) Sleep(key string, d time.Duration) error {
	_, err := c.pause(map[string]any{"key": key, "kind": "sleep", "duration_ms": max(1, d.Milliseconds())})
	return err
}

// SleepUntil pauses the step until t; the time is recorded, so replays match.
func (c *Context) SleepUntil(key string, t time.Time) error {
	_, err := c.pause(map[string]any{"key": key, "kind": "sleep", "until_unix_ms": t.UnixMilli()})
	return err
}

// WaitOptions tune Wait. Schema (the input_schema subset of JSON Schema) makes
// Loom refuse a signal whose value does not satisfy it (signal_schema_mismatch):
// the step keeps waiting and the code only sees a well-formed value.
type WaitOptions struct {
	Schema any
}

// Wait waits up to timeout for the named signal: (value, true) or (nil, false) on timeout.
func (c *Context) Wait(key, signal string, timeout time.Duration, opts ...WaitOptions) (json.RawMessage, bool, error) {
	fields := map[string]any{"key": key, "kind": "wait", "signal_name": signal, "timeout_ms": timeout.Milliseconds()}
	if len(opts) > 0 && opts[0].Schema != nil {
		fields["signal_schema"] = opts[0].Schema
	}
	r, err := c.pause(fields)
	if err != nil {
		return nil, false, err
	}
	if r.WaitOutcome == "timed_out" {
		return nil, false, nil
	}
	return r.Result, true, nil
}

// Respond answers the request that resumed the wait recorded under key (see
// Client.SendRequest): the caller receives value. A later attempt may repeat the
// same response; another value is a journal_conflict.
func (c *Context) Respond(key string, value any) error {
	_, err := c.begin(map[string]any{"key": key, "kind": "respond", "input": value})
	return err
}

// Condition matches an event payload path with one operator, or groups
// conditions; build it with Equals, NotEquals, Where, AnyOf or AllOf.
type Condition map[string]any

// Where matches a payload whose value at path satisfies op: "equals",
// "not_equals", "in", "not_in" (value a list), "gt", "gte", "lt", "lte" (a number
// or string), "exists" (a bool), "contains" or "starts_with".
func Where(path []string, op string, value any) Condition {
	return Condition{"path": path, op: value}
}

// Equals matches a payload whose value at path equals value.
func Equals(path []string, value any) Condition { return Condition{"path": path, "equals": value} }

// AnyOf matches when any of 1..8 conditions or groups does, for an "or" across
// different paths. Groups nest up to 4 levels with at most 32 conditions in all.
func AnyOf(conditions ...Condition) Condition { return Condition{"any_of": conditions} }

// AllOf matches when all of 1..8 conditions or groups do (inside an AnyOf).
func AllOf(conditions ...Condition) Condition { return Condition{"all_of": conditions} }

// NotEquals matches a payload whose value at path differs from value.
func NotEquals(path []string, value any) Condition {
	return Condition{"path": path, "not_equals": value}
}

// Event is a published event a step received.
type Event struct {
	ID      string          `json:"id"`
	Type    string          `json:"type"`
	Payload json.RawMessage `json:"payload"`
}

// WaitForEvent waits up to timeout for the next event of eventType published in
// this run's scope whose payload matches every condition (at most 8). It returns
// nil on timeout. Only events published after the wait was recorded count.
func (c *Context) WaitForEvent(key, eventType string, timeout time.Duration, match ...Condition) (*Event, error) {
	if match == nil {
		match = []Condition{}
	}
	r, err := c.pause(map[string]any{"key": key, "kind": "event", "event_type": eventType, "filter": match,
		"timeout_ms": timeout.Milliseconds()})
	if err != nil || r.WaitOutcome == "timed_out" {
		return nil, err
	}
	var e Event
	return &e, json.Unmarshal(r.Result, &e)
}

// Branch is one thing WaitAny waits for: set exactly one of Signal (with an
// optional Schema), Message (the run's next message), Event (with an
// optional Match) or Child (the spawn key of a child this step started, which
// finishing wins with {status, workflow_id, output}). Name identifies it in
// the result; "timeout" is reserved.
type Branch struct {
	Name    string
	Signal  string
	Schema  any
	Message bool
	Event   string
	Match   []Condition
	Child   string
}

// Fired is the branch WaitAny resumed with: Name "timeout" (and a null Value)
// when nothing came in time. A message's Value is a Message, an event's an Event.
type Fired struct {
	Name  string          `json:"name"`
	Value json.RawMessage `json:"value"`
}

// WaitAny waits for the first of up to 8 branches, recorded under key, without
// holding this worker; later attempts get the recorded answer.
func (c *Context) WaitAny(key string, timeout time.Duration, branches ...Branch) (Fired, error) {
	wire := make([]map[string]any, 0, len(branches))
	for _, b := range branches {
		switch {
		case b.Message:
			wire = append(wire, map[string]any{"name": b.Name, "message": true})
		case b.Child != "":
			wire = append(wire, map[string]any{"name": b.Name, "child": b.Child})
		case b.Event != "":
			match := b.Match
			if match == nil {
				match = []Condition{}
			}
			wire = append(wire, map[string]any{"name": b.Name, "event": b.Event, "filter": match})
		default:
			w := map[string]any{"name": b.Name, "signal": b.Signal}
			if b.Schema != nil {
				w["schema"] = b.Schema
			}
			wire = append(wire, w)
		}
	}
	r, err := c.pause(map[string]any{"key": key, "kind": "wait_any", "branches": wire, "timeout_ms": timeout.Milliseconds()})
	if err != nil {
		return Fired{}, err
	}
	if r.WaitOutcome == "timed_out" {
		return Fired{Name: "timeout", Value: json.RawMessage("null")}, nil
	}
	return decode[Fired](r.Result)
}

// Message is one message sent to the run's inbox.
type Message struct {
	MessageID    string          `json:"message_id"`
	Sequence     int64           `json:"sequence"`
	Value        json.RawMessage `json:"value"`
	SentAtUnixMs int64           `json:"sent_at_unix_ms"`
}

// Receive takes the next message sent to this run, in send order. If none is
// queued it waits up to timeout without holding this worker and returns nil on
// timeout; a zero timeout never waits. Use a new key for each receive.
func (c *Context) Receive(key string, timeout time.Duration) (*Message, error) {
	r, err := c.pause(map[string]any{"key": key, "kind": "receive", "timeout_ms": timeout.Milliseconds()})
	if err != nil || len(r.Result) == 0 || string(r.Result) == "null" {
		return nil, err
	}
	var m Message
	return &m, json.Unmarshal(r.Result, &m)
}

// Waitpoint is a token whose URL delivers one signal to this step without a credential.
type Waitpoint struct {
	Token string
	URL   string
}

// Ask asks a person a question and waits up to timeout (0: 7 days) for the
// answer, given with Client.Answer or POST /v1/runs/:run/answers: (answer, true),
// or (nil, false) on timeout. question is any JSON shown to whoever answers;
// answerSchema (nil for none) is checked by Loom before an answer is accepted.
// Questions and answers are not encrypted by a payload codec.
func (c *Context) Ask(key string, question, answerSchema any, timeout time.Duration) (json.RawMessage, bool, error) {
	if timeout == 0 {
		timeout = 7 * 24 * time.Hour
	}
	fields := map[string]any{"key": key, "kind": "ask", "question": question, "timeout_ms": timeout.Milliseconds()}
	if answerSchema != nil {
		fields["answer_schema"] = answerSchema
	}
	r, err := c.pause(fields)
	if err != nil {
		return nil, false, err
	}
	if r.WaitOutcome == "timed_out" {
		return nil, false, nil
	}
	return r.Result, true, nil
}

// Patched reports whether this step runs code patched under changeID, to change
// code while runs are in flight: true the first time a step reaches it, unless an
// earlier attempt already went past this point without the marker (then false,
// so that run keeps its old calls). Recorded: later attempts take the same branch.
func (c *Context) Patched(changeID string) (bool, error) {
	r, err := c.begin(map[string]any{"key": "patch:" + changeID, "kind": "patch"})
	if err != nil {
		return false, err
	}
	var patched bool
	if err := json.Unmarshal(r.Result, &patched); err != nil {
		return false, err
	}
	return patched, nil
}

// CreateWaitpoint creates (or returns the recorded) token for signal; a POST of
// {"value": ...} to its URL delivers that signal once. Keep it secret.
func (c *Context) CreateWaitpoint(key, signal string) (Waitpoint, error) {
	r, err := c.begin(map[string]any{"key": key, "kind": "token", "signal_name": signal})
	if err != nil {
		return Waitpoint{}, err
	}
	var result struct {
		Token string `json:"token"`
	}
	if err := json.Unmarshal(r.Result, &result); err != nil {
		return Waitpoint{}, err
	}
	return Waitpoint{Token: result.Token, URL: c.client.URL + "/v1/waitpoints/" + url.PathEscape(result.Token)}, nil
}

// ContinueAs starts a run of the same definition with input (fresh deadline,
// journal and limits) and returns a *ContinueAsNew to return from the handler;
// the step completes with {"continued_as": id}.
func (c *Context) ContinueAs(input any) error {
	const key = "loom:continue"
	r, err := c.begin(map[string]any{"key": key, "kind": "continue", "input": input})
	if err != nil {
		return err
	}
	if r.State != "completed" {
		return &StepError{Key: key, Result: r.Result}
	}
	var result struct {
		WorkflowID string `json:"workflow_id"`
	}
	if err := json.Unmarshal(r.Result, &result); err != nil {
		return err
	}
	return &ContinueAsNew{WorkflowID: result.WorkflowID}
}

// Spawn starts a child run of the definition declared as name; returns its ID.
func (c *Context) Spawn(key, name string, input any) (string, error) {
	return c.spawn(map[string]any{"key": key, "kind": "spawn", "child": name, "input": input}, key)
}

// SpawnDetached starts a top-level run of the definition declared as name that
// outlives this one: it is not cancelled with this run and cannot be joined.
func (c *Context) SpawnDetached(key, name string, input any) (string, error) {
	return c.spawn(map[string]any{"key": key, "kind": "spawn", "child": name, "input": input, "detached": true}, key)
}

func (c *Context) spawn(entry map[string]any, key string) (string, error) {
	r, err := c.begin(entry)
	if err != nil {
		return "", err
	}
	if r.State != "completed" {
		return "", &StepError{Key: key, Result: r.Result}
	}
	var result struct {
		WorkflowID string `json:"workflow_id"`
	}
	return result.WorkflowID, json.Unmarshal(r.Result, &result)
}

// Child is a joined child run's outcome.
type Child struct {
	Status     string          `json:"status"`
	WorkflowID string          `json:"workflow_id"`
	Output     json.RawMessage `json:"output"`
}

// Join waits for spawned children (by spawn key) without holding this worker.
func (c *Context) Join(key string, spawnKeys ...string) (map[string]Child, error) {
	r, err := c.pause(map[string]any{"key": key, "kind": "join", "keys": spawnKeys})
	if err != nil {
		return nil, err
	}
	children := map[string]Child{}
	return children, json.Unmarshal(r.Result, &children)
}

// Emit appends data (JSON) to the run's output stream; returns its sequence.
func (c *Context) Emit(channel string, data any) (int64, error) {
	encoded, err := c.encode(data)
	if err != nil {
		return 0, err
	}
	body := map[string]any{"channel": channel, "data": encoded}
	for k, v := range c.identity {
		body[k] = v
	}
	var r struct {
		Sequence int64 `json:"sequence"`
	}
	err = c.post("/v1/worker/stream_emit", body, &r)
	return r.Sequence, err
}

// MetadataUpdate sets (Op "set", with Value) or deletes (Op "delete") one key.
type MetadataUpdate struct {
	Op    string `json:"op"`
	Key   string `json:"key"`
	Value any    `json:"value"`
}

// MarshalJSON leaves value out of a delete, and keeps a null value in a set.
func (u MetadataUpdate) MarshalJSON() ([]byte, error) {
	if u.Op == "delete" {
		return json.Marshal(map[string]string{"op": u.Op, "key": u.Key})
	}
	return json.Marshal(map[string]any{"op": u.Op, "key": u.Key, "value": u.Value})
}

// UpdateMetadata applies updates to the run's metadata, in order, atomically, and
// returns the result. Metadata is a small JSON object (progress, phase, counters)
// that clients read with the run; the last write wins and nothing is journaled.
func (c *Context) UpdateMetadata(updates ...MetadataUpdate) (map[string]json.RawMessage, error) {
	body := map[string]any{"updates": updates}
	for k, v := range c.identity {
		body[k] = v
	}
	var r struct {
		Metadata map[string]json.RawMessage `json:"metadata"`
	}
	err := c.post("/v1/worker/metadata", body, &r)
	return r.Metadata, err
}

// SetMetadata sets one metadata key.
func (c *Context) SetMetadata(key string, value any) error {
	_, err := c.UpdateMetadata(MetadataUpdate{Op: "set", Key: key, Value: value})
	return err
}

// Log records a structured log line in the run's output stream (channel "log").
func (c *Context) Log(level, message string, fields map[string]any) (int64, error) {
	if fields == nil {
		fields = map[string]any{}
	}
	return c.Emit("log", map[string]any{"level": level, "message": message, "fields": fields,
		"at_unix_ms": time.Now().UnixMilli()})
}
