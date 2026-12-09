// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"errors"
	"fmt"
	"sync"
)

// MapOptions tune Map and Parallel: Concurrency (1-64, zero: 8) and the Step
// options each call uses (Retry, OutputSchema, Cache, ...); Map sets each call's
// Input to its item. With FailFast no new call starts after a failure: running
// calls finish and are recorded, and items never started are skipped (which ones
// depends on timing).
type MapOptions struct {
	Concurrency int
	Step        StepOptions
	FailFast    bool
}

// Outcome is one item's result from MapSettled or ParallelSettled: OK with its
// Value, a recorded failure in Err, or Skipped (FailFast, never started).
type Outcome[R any] struct {
	OK      bool
	Value   R
	Err     *StepError
	Skipped bool
}

// Map runs fn for every item as its own journaled call key/0, key/1, ..., at most
// Concurrency at once, and returns the results in order. Each item is the call's
// recorded input, so a changed list is a journal divergence; completed items are
// not run again on a later attempt. If calls fail, the first failure (by index)
// is returned once the running ones have finished; a call that ends the attempt
// (a *Yield) ends it first. At most 256 items.
func Map[T, R any](c *Context, key string, effect Effect, items []T, fn func(StepInfo, T) (R, error), opts ...MapOptions) ([]R, error) {
	calls, o, err := mapCalls(c, key, effect, items, fn, opts)
	if err != nil {
		return nil, err
	}
	return firstFailure(concurrently(calls, o.Concurrency, o.FailFast))
}

// MapSettled is Map returning every item's Outcome instead of the first failure:
// a recorded failure (a *StepError) is an Outcome; an error the journal did not
// record (it fails the attempt) and a *Yield are still returned as errors.
func MapSettled[T, R any](c *Context, key string, effect Effect, items []T, fn func(StepInfo, T) (R, error), opts ...MapOptions) ([]Outcome[R], error) {
	calls, o, err := mapCalls(c, key, effect, items, fn, opts)
	if err != nil {
		return nil, err
	}
	return settled(concurrently(calls, o.Concurrency, o.FailFast))
}

func mapCalls[T, R any](c *Context, key string, effect Effect, items []T, fn func(StepInfo, T) (R, error), opts []MapOptions) ([]func() (R, error), MapOptions, error) {
	var o MapOptions
	if len(opts) > 0 {
		o = opts[0]
	}
	if len(items) > 256 {
		return nil, o, errors.New("loom: Map takes at most 256 items")
	}
	calls := make([]func() (R, error), len(items))
	for i, item := range items {
		i, item := i, item
		step := o.Step
		step.Input = item
		calls[i] = func() (R, error) {
			return Step(c, fmt.Sprintf("%s/%d", key, i), effect, func(info StepInfo) (R, error) { return fn(info, item) }, step)
		}
	}
	return calls, o, nil
}

// Parallel runs different journaled calls at once (calls by key) and returns
// their results by key; failures are returned as by Map.
func Parallel(c *Context, effect Effect, calls map[string]func(StepInfo) (any, error), opts ...MapOptions) (map[string]any, error) {
	keys, thunks, o := parallelCalls(c, effect, calls, opts)
	results, err := firstFailure(concurrently(thunks, o.Concurrency, o.FailFast))
	if err != nil {
		return nil, err
	}
	out := make(map[string]any, len(keys))
	for i, k := range keys {
		out[k] = results[i]
	}
	return out, nil
}

// ParallelSettled is Parallel returning every call's Outcome, as MapSettled does.
func ParallelSettled(c *Context, effect Effect, calls map[string]func(StepInfo) (any, error), opts ...MapOptions) (map[string]Outcome[any], error) {
	keys, thunks, o := parallelCalls(c, effect, calls, opts)
	outcomes, err := settled(concurrently(thunks, o.Concurrency, o.FailFast))
	if err != nil {
		return nil, err
	}
	out := make(map[string]Outcome[any], len(keys))
	for i, k := range keys {
		out[k] = outcomes[i]
	}
	return out, nil
}

func parallelCalls(c *Context, effect Effect, calls map[string]func(StepInfo) (any, error), opts []MapOptions) ([]string, []func() (any, error), MapOptions) {
	var o MapOptions
	if len(opts) > 0 {
		o = opts[0]
	}
	keys := make([]string, 0, len(calls))
	for k := range calls {
		keys = append(keys, k)
	}
	thunks := make([]func() (any, error), len(keys))
	for i, k := range keys {
		k := k
		thunks[i] = func() (any, error) { return Step(c, k, effect, calls[k], o.Step) }
	}
	return keys, thunks, o
}

// FanOut starts one child run of the declared definition name per input (spawn
// keys key/0, ...) and waits for them all; it returns the children in input
// order. At most 64 children.
func (c *Context) FanOut(key, name string, inputs []any) ([]Child, error) {
	if len(inputs) < 1 || len(inputs) > 64 {
		return nil, errors.New("loom: FanOut takes 1 to 64 inputs")
	}
	keys := make([]string, len(inputs))
	for i, input := range inputs {
		keys[i] = fmt.Sprintf("%s/%d", key, i)
		if _, err := c.Spawn(keys[i], name, input); err != nil {
			return nil, err
		}
	}
	joined, err := c.Join(key+"/join", keys...)
	if err != nil {
		return nil, err
	}
	out := make([]Child, len(keys))
	for i, k := range keys {
		out[i] = joined[k]
	}
	return out, nil
}

type ran[R any] struct {
	results []R
	errs    []error
	started []bool
	err     error
}

func concurrently[R any](calls []func() (R, error), concurrency int, failFast bool) ran[R] {
	if concurrency == 0 {
		concurrency = 8
	}
	if concurrency < 1 || concurrency > 64 {
		return ran[R]{err: errors.New("loom: concurrency is 1 to 64")}
	}
	out := ran[R]{results: make([]R, len(calls)), errs: make([]error, len(calls)), started: make([]bool, len(calls))}
	var mu sync.Mutex
	next, failed := 0, false
	var wg sync.WaitGroup
	lanes := min(concurrency, len(calls))
	for l := 0; l < lanes; l++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			for {
				mu.Lock()
				if next >= len(calls) || (failFast && failed) {
					mu.Unlock()
					return
				}
				i := next
				next++
				out.started[i] = true
				mu.Unlock()
				result, err := calls[i]()
				mu.Lock()
				out.results[i], out.errs[i] = result, err
				if err != nil {
					failed = true
				}
				mu.Unlock()
			}
		}()
	}
	wg.Wait()
	// A *Yield ends the attempt before any call's failure.
	for _, err := range out.errs {
		if IsYield(err) {
			out.err = err
			break
		}
	}
	return out
}

func firstFailure[R any](r ran[R]) ([]R, error) {
	if r.err != nil {
		return nil, r.err
	}
	for _, err := range r.errs {
		if err != nil {
			return nil, err
		}
	}
	return r.results, nil
}

func settled[R any](r ran[R]) ([]Outcome[R], error) {
	if r.err != nil {
		return nil, r.err
	}
	out := make([]Outcome[R], len(r.results))
	for i := range r.results {
		var stepErr *StepError
		switch {
		case !r.started[i]:
			out[i] = Outcome[R]{Skipped: true}
		case r.errs[i] == nil:
			out[i] = Outcome[R]{OK: true, Value: r.results[i]}
		case errors.As(r.errs[i], &stepErr):
			out[i] = Outcome[R]{Err: stepErr}
		default:
			// A failure the journal did not record fails the attempt, even when settling.
			return nil, r.errs[i]
		}
	}
	return out, nil
}
