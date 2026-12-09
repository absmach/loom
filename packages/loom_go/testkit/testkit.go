// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Package testkit runs a workflow against a local Loom dev server with the
// handlers under test, in the test's own process, and shows what happened.
//
//	env := testkit.New("")  // LOOM_DEV_URL, or http://127.0.0.1:7070
//	run, err := env.Run(ctx, "research", "1", map[string]any{"topic": "loom"},
//		map[loom.Operation]loom.Handler{{Name: "agent.research", Version: "1"}: research},
//		testkit.Mocks{"search": map[string]any{"hits": 3}})
//	// run.Status() == "completed", run.Ran["search"] == 0
//
// The dev server (mix loom.serve --workflows DIR) is the real engine on memory
// storage with a virtual clock, so journaling, replay, retries, pauses and faults
// behave as in production. Run drives the run until it finishes or waits for
// someone: it works the attempts of the run (and of the runs it started) with the
// handlers and skips the virtual clock while the run waits on time alone, so a
// run that sleeps for a week takes milliseconds. A run waiting for a signal, an
// answer or an approval returns with Status() "waiting"; act (Signal, Answer)
// and call Resume.
package testkit

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"os"
	"strings"
	"sync"
	"time"

	loom "github.com/absmach/loom/packages/loom_go"
)

var finished = map[string]bool{"completed": true, "failed": true, "cancelled": true, "rejected": true}

// halted run statuses wait for a person or another system.
var halted = map[string]bool{"paused": true, "suspended": true, "held": true, "waiting_for_approval": true}

// Env is a connection to a dev server: the application Client and a worker
// credential for the handlers.
type Env struct {
	URL    string
	Client *loom.Client
	Codec  loom.Codec
	worker *loom.Client
}

// New connects to url ("" for LOOM_DEV_URL, or http://127.0.0.1:7070) with the
// dev server's tokens.
func New(url string) *Env {
	if url == "" {
		url = os.Getenv("LOOM_DEV_URL")
	}
	if url == "" {
		url = "http://127.0.0.1:7070"
	}
	return &Env{URL: url, Client: loom.NewClient(url, "dev"), worker: loom.NewClient(url, "dev-worker")}
}

// Mocks maps journaled call keys to what the call returns instead of running: a
// value, a func() (any, error) called each time the call would run, or an error.
// Mocked calls are journaled like real ones.
type Mocks map[string]any

// Run submits a run and drives it (see the package documentation) for up to 30 s.
func (e *Env) Run(ctx context.Context, workflow, version string, input any, handlers map[loom.Operation]loom.Handler, mocks Mocks) (*Run, error) {
	e.Client.Codec = e.Codec
	id, err := e.Client.Submit(ctx, loom.Submission{CommandID: "test-" + random(), Workflow: workflow, Version: version, Input: input})
	if err != nil {
		return nil, err
	}
	r := &Run{WorkflowID: id, Ran: map[string]int{}, env: e, mocks: mocks}
	r.worker = &loom.Worker{Client: e.worker, Handlers: handlers, Name: "test-" + random()[:8], Codec: e.Codec,
		Logger: quiet(), Hooks: loom.Hooks{Middleware: []func(*loom.Context, func() (any, error)) (any, error){r.mocked}}}
	return r, r.Resume(ctx, 30*time.Second)
}

// Run is a run under test.
type Run struct {
	WorkflowID string
	// Snapshot is the run as last read.
	Snapshot loom.Run
	// Ran counts how often each journaled call's code really ran (mocked: 0).
	Ran map[string]int

	env     *Env
	mocks   Mocks
	worker  *loom.Worker
	settled bool
	noClock bool
	mu      sync.Mutex
}

// Status is the run's status, or "waiting" while it waits for someone.
func (r *Run) Status() string {
	status := r.Snapshot.Status()
	if !finished[status] && r.settled {
		return "waiting"
	}
	return status
}

// Output is a single step's output, or the completed steps' outputs by step ID.
func (r *Run) Output() any {
	steps, _ := r.Snapshot["steps"].([]any)
	if len(steps) == 1 {
		return steps[0].(map[string]any)["output"]
	}
	out := map[string]any{}
	for _, s := range steps {
		step := s.(map[string]any)
		if step["status"] == "completed" {
			out[fmt.Sprint(step["id"])] = step["output"]
		}
	}
	return out
}

// Step is one step of the snapshot, or nil.
func (r *Run) Step(id string) map[string]any {
	steps, _ := r.Snapshot["steps"].([]any)
	for _, s := range steps {
		if step := s.(map[string]any); step["id"] == id {
			return step
		}
	}
	return nil
}

// Questions are the questions the run's steps asked and wait on.
func (r *Run) Questions() []any {
	q, _ := r.Snapshot["questions"].([]any)
	return q
}

// Journal is a step's journal entries.
func (r *Run) Journal(ctx context.Context, stepID string) ([]any, error) {
	j, err := r.env.Client.Journal(ctx, r.WorkflowID, stepID)
	if err != nil {
		return nil, err
	}
	entries, _ := j["entries"].([]any)
	return entries, nil
}

// Signal delivers a signal to a step.
func (r *Run) Signal(ctx context.Context, stepID, name string, value any) error {
	_, err := r.env.Client.Signal(ctx, r.WorkflowID, stepID, name, value, "test-"+random())
	return err
}

// Answer answers the question a step asked (Context.Ask); key "" for its open one.
func (r *Run) Answer(ctx context.Context, stepID string, answer any, key string) error {
	_, err := r.env.Client.Answer(ctx, r.WorkflowID, stepID, key, answer, "test-"+random())
	return err
}

// Resume drives the run until it finishes or waits for someone.
func (r *Run) Resume(ctx context.Context, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	idle := 0
	r.settled = false
	for time.Now().Before(deadline) {
		handled, err := r.work(ctx)
		if err != nil {
			return err
		}
		if r.Snapshot, err = r.env.Client.GetRun(ctx, r.WorkflowID); err != nil {
			return err
		}
		if finished[r.Snapshot.Status()] {
			return nil
		}
		if handled > 0 || r.skip(ctx) {
			idle = 0
			continue
		}
		// Nothing to run and no timer due: once the run stays waiting on
		// someone for a moment, hand it back to the test.
		if idle++; idle >= 5 && r.halted() {
			r.settled = true
			return nil
		}
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(20 * time.Millisecond):
		}
	}
	return fmt.Errorf("testkit: run %s still %s after %s", r.WorkflowID, r.Snapshot.Status(), timeout)
}

func (r *Run) halted() bool {
	if halted[r.Snapshot.Status()] {
		return true
	}
	steps, _ := r.Snapshot["steps"].([]any)
	for _, s := range steps {
		if strings.HasPrefix(fmt.Sprint(s.(map[string]any)["status"]), "waiting") {
			return true
		}
	}
	return false
}

// work runs the attempts of this run and of the runs it started, and no other
// run's (tests may share a dev server).
func (r *Run) work(ctx context.Context) (int, error) {
	attempts, err := r.worker.Discover(ctx)
	if err != nil {
		return 0, err
	}
	var mine map[string]bool
	handled := 0
	for _, a := range attempts {
		if a.WorkflowID != r.WorkflowID {
			if mine == nil {
				mine = r.children(ctx)
			}
			if !mine[a.WorkflowID] {
				continue
			}
		}
		ok, err := r.worker.Handle(ctx, a)
		if err != nil {
			return handled, err
		}
		if ok {
			handled++
		}
	}
	return handled, nil
}

// children are the runs this run started (spawns, children, continue-as-new),
// from its journals.
func (r *Run) children(ctx context.Context) map[string]bool {
	found := map[string]bool{}
	queue := []string{r.WorkflowID}
	for len(queue) > 0 {
		id := queue[len(queue)-1]
		queue = queue[:len(queue)-1]
		run, err := r.env.Client.GetRun(ctx, id)
		if err != nil {
			continue
		}
		steps, _ := run["steps"].([]any)
		for _, s := range steps {
			j, err := r.env.Client.Journal(ctx, id, fmt.Sprint(s.(map[string]any)["id"]))
			if err != nil {
				continue
			}
			entries, _ := j["entries"].([]any)
			for _, e := range entries {
				entry := e.(map[string]any)
				result, _ := entry["result"].(map[string]any)
				child, _ := result["workflow_id"].(string)
				if child == "" {
					child, _ = result["continued_as"].(string)
				}
				kind := entry["kind"]
				if (kind == "spawn" || kind == "continue") && child != "" && !found[child] {
					found[child] = true
					queue = append(queue, child)
				}
			}
		}
	}
	return found
}

// skip jumps the dev server's clock while this run waits on time alone.
func (r *Run) skip(ctx context.Context) bool {
	if r.noClock {
		return false
	}
	reply, err := r.env.Client.SkipTime(ctx, r.WorkflowID)
	if err != nil {
		var loomErr *loom.Error
		if errors.As(err, &loomErr) {
			r.noClock = true
		}
		return false
	}
	return reply["skipped"] == true
}

// mocked counts real call executions and answers mocked calls.
func (r *Run) mocked(c *loom.Context, next func() (any, error)) (any, error) {
	c.InterceptCalls(func(key string, call func() (any, error)) (any, error) {
		r.mu.Lock()
		if _, ok := r.Ran[key]; !ok {
			r.Ran[key] = 0
		}
		mock, mocked := r.mocks[key]
		if !mocked {
			r.Ran[key]++
		}
		r.mu.Unlock()
		if !mocked {
			return call()
		}
		switch m := mock.(type) {
		case error:
			return nil, m
		case func() (any, error):
			return m()
		default:
			return m, nil
		}
	})
	return next()
}

func random() string {
	b := make([]byte, 16)
	_, _ = rand.Read(b)
	return hex.EncodeToString(b)
}

func quiet() *slog.Logger { return slog.New(slog.NewTextHandler(io.Discard, nil)) }
