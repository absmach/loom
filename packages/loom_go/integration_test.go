// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
)

// Against a running Loom host: the Go run client submits a run, signals the step
// waiting for it, reads its events, journal and list, and replays and cancels it.
func TestIntegrationRunClient(t *testing.T) {
	url := os.Getenv("LOOM_URL")
	if url == "" {
		t.Skip("LOOM_URL is not set")
	}
	ctx := context.Background()
	app := NewClient(url, "app")
	worker := &Worker{Client: NewClient(url, "worker"), Name: fmt.Sprintf("go-client-%d", time.Now().UnixNano()), Logger: quiet,
		Handlers: map[Operation]Handler{{"agent.research", "1"}: func(c *Context) (any, error) {
			value, ok, err := c.Wait("approval", "approved", time.Minute)
			if err != nil {
				return nil, err
			}
			return map[string]any{"signalled": ok, "value": value}, nil
		}}}
	tag := fmt.Sprintf("go-client-%d", time.Now().UnixNano())
	sub := Submission{CommandID: tag, Workflow: "research", Version: "1", Input: map[string]any{}, Tags: []string{tag}}
	id, err := app.Submit(ctx, sub)
	if err != nil {
		t.Fatal(err)
	}
	if same, err := app.Submit(ctx, sub); err != nil || same != id {
		t.Fatalf("resubmission %v %v", same, err)
	}
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		if _, err := worker.RunOnce(ctx); err != nil {
			t.Fatal(err)
		}
		run, err := app.GetRun(ctx, id)
		if err != nil {
			t.Fatal(err)
		}
		steps, _ := run["steps"].([]any)
		if len(steps) > 0 && steps[0].(map[string]any)["status"] == "waiting_signal" {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}
	if _, err := app.Signal(ctx, id, "agent", "approved", map[string]any{"by": "go"}, "approve"); err != nil {
		t.Fatal(err)
	}
	wait, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	done := make(chan Run, 1)
	go func() { run, _ := app.WaitFor(wait, id); done <- run }()
	var run Run
	for run == nil {
		_, _ = worker.RunOnce(wait)
		select {
		case run = <-done:
		case <-time.After(100 * time.Millisecond):
		}
	}
	if run.Status() != "completed" {
		t.Fatalf("run %v", run.Status())
	}
	events, err := app.Events(ctx, id, 0, 100)
	if err != nil || !strings.Contains(fmt.Sprint(events["events"]), "workflow_submitted") {
		t.Fatalf("events %v %v", events, err)
	}
	journal, err := app.Journal(ctx, id, "agent")
	if err != nil || !strings.Contains(fmt.Sprint(journal["entries"]), "approval") {
		t.Fatalf("journal %v %v", journal, err)
	}
	page, err := app.ListRuns(ctx, ListOptions{Tag: tag})
	if err != nil || len(page.Workflows) != 1 || page.Workflows[0].ID() != id {
		t.Fatalf("list %v %v", page, err)
	}
	again, err := app.Replay(ctx, id, tag+"-again", nil)
	if err != nil {
		t.Fatal(err)
	}
	againID, _ := again["workflow_id"].(string)
	if _, err := app.Cancel(ctx, againID, "stop", "not needed"); err != nil {
		t.Fatal(err)
	}
	if run, err := app.WaitFor(wait, againID, "cancelled"); err != nil || run.Status() != "cancelled" {
		t.Fatalf("replay %v %v", run.Status(), err)
	}
}

// Schedules and event triggers are created, read and changed from the client.
func TestIntegrationSchedulesAndEventTriggers(t *testing.T) {
	url := os.Getenv("LOOM_URL")
	if url == "" {
		t.Skip("LOOM_URL is not set")
	}
	ctx := context.Background()
	app := NewClient(url, "app")
	sid := fmt.Sprintf("go-sched-%d", time.Now().UnixNano())
	// A day ahead and paused: only the trigger starts a run, on the push workflow.
	created, err := app.CreateSchedule(ctx, Schedule{CommandID: sid + "-create", ScheduleID: sid, Workflow: "push_research",
		Version: "1", Input: map[string]any{"mode": "ok", "id": sid}, Interval: time.Hour,
		StartAt: time.Now().Add(24 * time.Hour)})
	if err != nil || created["revision"] != float64(1) {
		t.Fatalf("create %v %v", created, err)
	}
	if on, err := app.SetSchedule(ctx, sid, true, "go", sid+"-on"); err != nil || on["enabled"] != true {
		t.Fatalf("enable %v %v", on, err)
	}
	if _, err := app.TriggerSchedule(ctx, sid, "now", sid+"-now"); err != nil {
		t.Fatal(err)
	}
	if receipt, err := app.ScheduleResult(ctx, sid+"-now"); err != nil || receipt["operation"] != "trigger_schedule" {
		t.Fatalf("receipt %v %v", receipt, err)
	}
	var occurrences []any
	for deadline := time.Now().Add(10 * time.Second); len(occurrences) == 0 && time.Now().Before(deadline); time.Sleep(100 * time.Millisecond) {
		history, err := app.ScheduleHistory(ctx, sid, 0, 100)
		if err != nil {
			t.Fatal(err)
		}
		occurrences, _ = history["occurrences"].([]any)
	}
	if len(occurrences) == 0 {
		t.Fatal("the trigger left no occurrence")
	}
	if off, err := app.SetSchedule(ctx, sid, false, "stop", sid+"-off"); err != nil || off["enabled"] != false {
		t.Fatalf("pause %v %v", off, err)
	}
	tid := fmt.Sprintf("go-trigger-%d", time.Now().UnixNano())
	if _, err := app.CreateEventTrigger(ctx, EventTrigger{CommandID: tid + "-create", TriggerID: tid, EventType: "test.paid",
		Workflow: "push_research", Version: "1", Input: map[string]any{"mode": "ok", "id": tid},
		Match: []Condition{Where([]string{"amount"}, "gte", 100)}}); err != nil {
		t.Fatal(err)
	}
	if off, err := app.SetEventTrigger(ctx, tid, false, "stop", tid+"-off"); err != nil || off["enabled"] != false {
		t.Fatalf("disable %v %v", off, err)
	}
	if got, err := app.GetEventTrigger(ctx, tid); err != nil || got["enabled"] != false {
		t.Fatalf("trigger %v %v", got, err)
	}
}

// Map runs calls concurrently and a later attempt replays them; FanOut joins children.
func TestIntegrationMapAndFanOut(t *testing.T) {
	url := os.Getenv("LOOM_URL")
	if url == "" {
		t.Skip("LOOM_URL is not set")
	}
	ctx := context.Background()
	app := NewClient(url, "app")
	var mu sync.Mutex
	looks := map[int]int{}
	worker := &Worker{Client: NewClient(url, "worker"), Name: fmt.Sprintf("go-map-%d", time.Now().UnixNano()), Logger: quiet,
		Handlers: map[Operation]Handler{
			{"agent.research", "1"}: func(c *Context) (any, error) {
				look := func(_ StepInfo, n int) (int, error) {
					mu.Lock()
					looks[n]++
					mu.Unlock()
					return n * 10, nil
				}
				first, err := Map(c, "look", ReadOnly, []int{1, 2, 3, 4}, look, MapOptions{Concurrency: 2})
				if err != nil {
					return nil, err
				}
				if err := c.Sleep("between", 50*time.Millisecond); err != nil {
					return nil, err
				}
				again, err := Map(c, "look", ReadOnly, []int{1, 2, 3, 4}, look, MapOptions{Concurrency: 2})
				if err != nil {
					return nil, err
				}
				kids, err := c.FanOut("kids", "leaf", []any{map[string]any{"n": 1}, map[string]any{"n": 2}})
				if err != nil {
					return nil, err
				}
				return map[string]any{"first": first, "again": again, "kids": []any{kids[0].Output, kids[1].Output}}, nil
			},
			{"leaf.echo", "1"}: func(c *Context) (any, error) {
				var input struct{ N int }
				if err := c.WorkflowInput(&input); err != nil {
					return nil, err
				}
				return map[string]any{"echo": input.N}, nil
			},
		}}
	tag := fmt.Sprintf("go-map-%d", time.Now().UnixNano())
	id, err := app.Submit(ctx, Submission{CommandID: tag, Workflow: "research", Version: "1", Input: map[string]any{}})
	if err != nil {
		t.Fatal(err)
	}
	wait, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	done := make(chan Run, 1)
	go func() { run, _ := app.WaitFor(wait, id); done <- run }()
	var run Run
	for run == nil {
		_, _ = worker.RunOnce(wait)
		select {
		case run = <-done:
		case <-time.After(100 * time.Millisecond):
		}
	}
	steps, _ := run["steps"].([]any)
	output := fmt.Sprint(steps[0].(map[string]any)["output"])
	if run.Status() != "completed" || output != "map[again:[10 20 30 40] first:[10 20 30 40] kids:[map[leaf:map[echo:1]] map[leaf:map[echo:2]]]]" ||
		fmt.Sprint(looks) != "map[1:1 2:1 3:1 4:1]" {
		t.Fatalf("run %v %s looks %v", run.Status(), output, looks)
	}
}

// Values far over Loom's limits travel as references to a blob store.
func TestIntegrationOffloading(t *testing.T) {
	url := os.Getenv("LOOM_URL")
	if url == "" {
		t.Skip("LOOM_URL is not set")
	}
	ctx := context.Background()
	codec := &OffloadingCodec{Store: FileBlobStore{Dir: t.TempDir()}, Threshold: 1024}
	app := NewClient(url, "app")
	app.Codec = codec
	raw := NewClient(url, "app")
	doc := strings.Repeat("lorem ipsum ", 25_000)
	worker := &Worker{Client: NewClient(url, "worker"), Name: fmt.Sprintf("go-big-%d", time.Now().UnixNano()), Logger: quiet,
		Codec: codec, Handlers: map[Operation]Handler{{"agent.research", "1"}: func(c *Context) (any, error) {
			var input struct {
				Doc string `json:"doc"`
			}
			if err := c.WorkflowInput(&input); err != nil {
				return nil, err
			}
			shouted, err := Step(c, "shout", ReadOnly, func(StepInfo) (string, error) { return strings.ToUpper(input.Doc), nil },
				StepOptions{Input: map[string]any{"doc": input.Doc}})
			if err != nil {
				return nil, err
			}
			return map[string]any{"length": len(shouted), "doc": shouted}, nil
		}}}
	tag := fmt.Sprintf("go-big-%d", time.Now().UnixNano())
	id, err := app.Submit(ctx, Submission{CommandID: tag, Workflow: "research", Version: "1", Input: map[string]any{"doc": doc}})
	if err != nil {
		t.Fatal(err)
	}
	for deadline := time.Now().Add(20 * time.Second); time.Now().Before(deadline); {
		run, err := raw.GetRun(ctx, id)
		if err != nil {
			t.Fatal(err)
		}
		if run.Status() == "completed" {
			break
		}
		if _, err := worker.RunOnce(ctx); err != nil {
			t.Fatal(err)
		}
	}
	decoded, err := app.GetRun(ctx, id)
	if err != nil {
		t.Fatal(err)
	}
	output := decoded["steps"].([]any)[0].(map[string]any)["output"].(map[string]any)
	if output["doc"] != strings.ToUpper(doc) || fmt.Sprint(output["length"]) != fmt.Sprint(len(doc)) {
		t.Fatalf("output %.80v", output)
	}
	stored, err := raw.GetRun(ctx, id)
	if err != nil {
		t.Fatal(err)
	}
	if ref, _ := json.Marshal(stored["steps"].([]any)[0].(map[string]any)["output"]); !isOffloaded(ref) {
		t.Fatalf("Loom holds %.80s", ref)
	}
}

// A run a Go worker recorded is replayed against the same and changed code.
func TestIntegrationReplay(t *testing.T) {
	url := os.Getenv("LOOM_URL")
	if url == "" {
		t.Skip("LOOM_URL is not set")
	}
	ctx := context.Background()
	app := NewClient(url, "app")
	ran := 0
	input := map[string]any{"q": "café ☕", "limit": 2.5, "filters": map[string]any{"z": []any{1, nil, true}, "a": map[string]any{}}}
	handler := func(c *Context) (any, error) {
		hits, err := Step(c, "search", ReadOnly, func(StepInfo) (int, error) { ran++; return 3, nil }, StepOptions{Input: input})
		if err != nil {
			return nil, err
		}
		id, err := Step(c, "charge", IdempotentMutation, func(StepInfo) (string, error) { ran++; return "c1", nil },
			StepOptions{Input: map[string]any{"amount": 5}})
		if err != nil {
			return nil, err
		}
		return map[string]any{"hits": hits, "charge": id}, nil
	}
	worker := &Worker{Client: NewClient(url, "worker"), Name: fmt.Sprintf("go-replay-%d", time.Now().UnixNano()), Logger: quiet,
		Handlers: map[Operation]Handler{{"agent.research", "1"}: handler}}
	tag := fmt.Sprintf("go-replay-%d", time.Now().UnixNano())
	id, err := app.Submit(ctx, Submission{CommandID: tag, Workflow: "research", Version: "1", Input: map[string]any{}})
	if err != nil {
		t.Fatal(err)
	}
	wait, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	done := make(chan Run, 1)
	go func() { run, _ := app.WaitFor(wait, id); done <- run }()
	for run := Run(nil); run == nil; {
		_, _ = worker.RunOnce(wait)
		select {
		case run = <-done:
		case <-time.After(100 * time.Millisecond):
		}
	}
	before := ran
	same, err := Replay(ctx, app, id, "agent", handler, nil)
	if err != nil || same.Status != "ok" || !same.Completed || fmt.Sprint(same.Requested) != "[search charge]" {
		t.Fatalf("same %+v %v", same, err)
	}
	changed, err := Replay(ctx, app, id, "agent", func(c *Context) (any, error) {
		_, err := Step(c, "search", ReadOnly, func(StepInfo) (int, error) { return 0, nil },
			StepOptions{Input: map[string]any{"q": "other"}})
		return nil, err
	}, nil)
	if err != nil || changed.Status != "diverged" || changed.Divergences[0].Reason != "input_changed" || changed.StoppedAt != "search" {
		t.Fatalf("changed %+v %v", changed, err)
	}
	effect, err := Replay(ctx, app, id, "agent", func(c *Context) (any, error) {
		if _, err := Step(c, "search", ReadOnly, func(StepInfo) (int, error) { return 0, nil }, StepOptions{Input: input}); err != nil {
			return nil, err
		}
		_, err := Step(c, "charge", Billable, func(StepInfo) (string, error) { return "", nil },
			StepOptions{Input: map[string]any{"amount": 5}})
		return nil, err
	}, nil)
	if err != nil || effect.Status != "diverged" || effect.Divergences[0].Reason != "effect_changed" {
		t.Fatalf("effect %+v %v", effect, err)
	}
	if ran != before {
		t.Fatalf("replay ran calls: %d then %d", before, ran)
	}
}

// A Go worker's calls retry by their own policy: in the worker, then across a
// long backoff that pauses the step.
func TestIntegrationStepRetry(t *testing.T) {
	url := os.Getenv("LOOM_URL")
	if url == "" {
		t.Skip("LOOM_URL is not set")
	}
	ctx := context.Background()
	app := NewClient(url, "app")
	runs := map[string]int{}
	flaky := func(name string, fails int) func(StepInfo) (string, error) {
		return func(StepInfo) (string, error) {
			if runs[name]++; runs[name] <= fails {
				return "", errors.New(name + " down")
			}
			return name, nil
		}
	}
	none := time.Duration(0)
	worker := &Worker{Client: NewClient(url, "worker"), Name: fmt.Sprintf("go-retry-%d", time.Now().UnixNano()), Logger: quiet,
		Handlers: map[Operation]Handler{{"agent.research", "1"}: func(c *Context) (any, error) {
			quick, err := Step(c, "quick", ReadOnly, flaky("quick", 2),
				StepOptions{Retry: &RetryPolicy{MaxAttempts: 3, InitialDelay: 20 * time.Millisecond}})
			if err != nil {
				return nil, err
			}
			slow, err := Step(c, "slow", ReadOnly, flaky("slow", 1),
				StepOptions{Retry: &RetryPolicy{MaxAttempts: 2, InitialDelay: 1200 * time.Millisecond}, Wait: &none})
			if err != nil {
				return nil, err
			}
			return map[string]any{"quick": quick, "slow": slow}, nil
		}}}
	tag := fmt.Sprintf("go-retry-%d", time.Now().UnixNano())
	id, err := app.Submit(ctx, Submission{CommandID: tag, Workflow: "research", Version: "1", Input: map[string]any{}})
	if err != nil {
		t.Fatal(err)
	}
	wait, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	done := make(chan Run, 1)
	go func() { run, _ := app.WaitFor(wait, id); done <- run }()
	var run Run
	for run == nil {
		_, _ = worker.RunOnce(wait)
		select {
		case run = <-done:
		case <-time.After(100 * time.Millisecond):
		}
	}
	steps, _ := run["steps"].([]any)
	if run.Status() != "completed" || fmt.Sprint(steps[0].(map[string]any)["output"]) != "map[quick:quick slow:slow]" ||
		runs["quick"] != 3 || runs["slow"] != 2 {
		t.Fatalf("run %v %v runs %v", run.Status(), steps, runs)
	}
}

// A Go worker asks a question; a person answers it through the run client.
func TestIntegrationAskAnswer(t *testing.T) {
	url := os.Getenv("LOOM_URL")
	if url == "" {
		t.Skip("LOOM_URL is not set")
	}
	ctx := context.Background()
	app := NewClient(url, "app")
	worker := &Worker{Client: NewClient(url, "worker"), Name: fmt.Sprintf("go-ask-%d", time.Now().UnixNano()), Logger: quiet,
		Handlers: map[Operation]Handler{{"agent.research", "1"}: func(c *Context) (any, error) {
			answer, ok, err := c.Ask("refund", map[string]any{"amount": 120},
				map[string]any{"type": "object", "required": []any{"approved"}}, time.Minute)
			if err != nil {
				return nil, err
			}
			return map[string]any{"answered": ok, "answer": answer}, nil
		}}}
	tag := fmt.Sprintf("go-ask-%d", time.Now().UnixNano())
	id, err := app.Submit(ctx, Submission{CommandID: tag, Workflow: "research", Version: "1", Input: map[string]any{}})
	if err != nil {
		t.Fatal(err)
	}
	var questions []any
	for deadline := time.Now().Add(10 * time.Second); len(questions) == 0 && time.Now().Before(deadline); {
		if _, err := worker.RunOnce(ctx); err != nil {
			t.Fatal(err)
		}
		run, err := app.GetRun(ctx, id)
		if err != nil {
			t.Fatal(err)
		}
		questions, _ = run["questions"].([]any)
		time.Sleep(100 * time.Millisecond)
	}
	if len(questions) != 1 || questions[0].(map[string]any)["key"] != "refund" {
		t.Fatalf("questions %v", questions)
	}
	var apiErr *Error
	if _, err := app.Answer(ctx, id, "agent", "", map[string]any{}, "bad"); !errors.As(err, &apiErr) || apiErr.Code != "answer_schema_mismatch" {
		t.Fatalf("bad answer %v", err)
	}
	if _, err := app.Answer(ctx, id, "agent", "refund", map[string]any{"approved": true}, "yes"); err != nil {
		t.Fatal(err)
	}
	wait, cancel := context.WithTimeout(ctx, 20*time.Second)
	defer cancel()
	done := make(chan Run, 1)
	go func() { run, _ := app.WaitFor(wait, id); done <- run }()
	var run Run
	for run == nil {
		_, _ = worker.RunOnce(wait)
		select {
		case run = <-done:
		case <-time.After(100 * time.Millisecond):
		}
	}
	steps, _ := run["steps"].([]any)
	if run.Status() != "completed" || len(steps) != 1 || fmt.Sprint(steps[0].(map[string]any)["output"]) != "map[answer:map[approved:true] answered:true]" {
		t.Fatalf("run %v %v", run.Status(), steps)
	}
}

// Against a running Loom host (LOOM_URL): requests sent before the step waits, and
// while it is busy between waits, are queued and answered at its waits in order.
func TestIntegrationRequestsQueueForTheStepsWaits(t *testing.T) {
	url := os.Getenv("LOOM_URL")
	if url == "" {
		t.Skip("LOOM_URL is not set")
	}
	ctx := context.Background()
	app := NewClient(url, "app")
	worker := &Worker{Client: NewClient(url, "worker"), Name: fmt.Sprintf("go-req-%d", time.Now().UnixNano()), Logger: quiet,
		Handlers: map[Operation]Handler{{"agent.research", "1"}: func(c *Context) (any, error) {
			var asked []string
			for _, key := range []string{"q1", "q2"} {
				value, ok, err := c.Wait(key, "question", time.Minute)
				if err != nil || !ok {
					return nil, err
				}
				var q struct{ Q string }
				if err := json.Unmarshal(value, &q); err != nil {
					return nil, err
				}
				if err := c.Respond(key, map[string]any{"answer": strings.ToUpper(q.Q)}); err != nil {
					return nil, err
				}
				asked = append(asked, q.Q)
				time.Sleep(200 * time.Millisecond) // busy before the next wait
			}
			return map[string]any{"asked": asked}, nil
		}}}
	tag := fmt.Sprintf("go-req-%d", time.Now().UnixNano())
	id, err := app.Submit(ctx, Submission{CommandID: tag, Workflow: "research", Version: "1", Input: map[string]any{}})
	if err != nil {
		t.Fatal(err)
	}
	type answer struct {
		value json.RawMessage
		err   error
	}
	ask := func(requestID, q string) chan answer {
		out := make(chan answer, 1)
		go func() {
			v, err := app.SendRequest(ctx, id, "agent", "question", requestID, map[string]any{"q": q}, 20*time.Second)
			out <- answer{v, err}
		}()
		return out
	}
	// No worker has run the step yet: both requests are queued, in order.
	first := ask(tag+"-a", "first")
	time.Sleep(100 * time.Millisecond)
	second := ask(tag+"-b", "second")
	time.Sleep(100 * time.Millisecond)
	wait, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	go func() {
		for wait.Err() == nil {
			_, _ = worker.RunOnce(wait)
			time.Sleep(50 * time.Millisecond)
		}
	}()
	for _, c := range []struct {
		got  chan answer
		want string
	}{{first, `{"answer":"FIRST"}`}, {second, `{"answer":"SECOND"}`}} {
		got := <-c.got
		if got.err != nil || string(got.value) != c.want {
			t.Fatalf("answer %s %v, want %s", got.value, got.err, c.want)
		}
	}
	again, err := app.SendRequest(ctx, id, "agent", "question", tag+"-a", map[string]any{"q": "first"}, 5*time.Second)
	if err != nil || string(again) != `{"answer":"FIRST"}` {
		t.Fatalf("retry %s %v", again, err)
	}
	run, err := app.WaitFor(wait, id)
	if err != nil || run.Status() != "completed" {
		t.Fatalf("run %v %v", run, err)
	}
}

// Against a running Loom host (LOOM_URL; see scripts/check_python_worker.py): a Go
// worker records a step, sleeps, then receives a message sent to the run, across
// three attempts, and the step's work runs once.
func TestIntegrationStepSleepReceive(t *testing.T) {
	url := os.Getenv("LOOM_URL")
	if url == "" {
		t.Skip("LOOM_URL is not set")
	}
	ctx := context.Background()
	app := NewClient(url, "app")
	plans := 0
	worker := &Worker{Client: NewClient(url, "worker"), Name: fmt.Sprintf("go-%d", time.Now().UnixNano()), Logger: quiet,
		Handlers: map[Operation]Handler{{"agent.research", "1"}: func(c *Context) (any, error) {
			plan, err := Step(c, "plan", Billable, func(StepInfo) (string, error) { plans++; return "outline", nil })
			if err != nil {
				return nil, err
			}
			if err := c.Sleep("nap", 50*time.Millisecond); err != nil {
				return nil, err
			}
			m, err := c.Receive("question", time.Minute)
			if err != nil {
				return nil, err
			}
			return map[string]any{"plan": plan, "question": m.Value}, nil
		}}}

	id := fmt.Sprintf("go-%d", time.Now().UnixNano())
	var submitted struct {
		WorkflowID string `json:"workflow_id"`
	}
	if err := app.Post(ctx, "/v1/runs", map[string]any{"command_id": id, "workflow": "research", "version": "1",
		"host_run_id": id, "input": map[string]any{"mode": "go"}}, &submitted); err != nil {
		t.Fatal(err)
	}
	run := submitted.WorkflowID

	type snapshot struct {
		Status string `json:"status"`
		Steps  []struct {
			Status   string          `json:"status"`
			Output   json.RawMessage `json:"output"`
			Attempts []struct {
				Status string `json:"status"`
			} `json:"attempts"`
		} `json:"steps"`
	}
	until := func(done func(snapshot) bool) snapshot {
		deadline := time.Now().Add(30 * time.Second)
		for time.Now().Before(deadline) {
			if _, err := worker.RunOnce(ctx); err != nil {
				t.Fatal(err)
			}
			var s snapshot
			if err := app.Get(ctx, "/v1/runs/"+run, &s); err != nil {
				t.Fatal(err)
			}
			if done(s) {
				return s
			}
			time.Sleep(50 * time.Millisecond)
		}
		t.Fatal("condition timed out")
		return snapshot{}
	}

	until(func(s snapshot) bool { return len(s.Steps) > 0 && s.Steps[0].Status == "waiting_signal" })
	if err := app.Post(ctx, "/v1/runs/"+run+"/messages", map[string]any{"message_id": "q1",
		"value": "what is loom?"}, nil); err != nil {
		t.Fatal(err)
	}
	done := until(func(s snapshot) bool { return s.Status == "completed" })
	if string(done.Steps[0].Output) != `{"plan":"outline","question":"what is loom?"}` {
		t.Fatalf("output %s", done.Steps[0].Output)
	}
	if plans != 1 {
		t.Fatalf("plan ran %d times", plans)
	}
	if n := len(done.Steps[0].Attempts); n != 3 {
		t.Fatalf("%d attempts", n)
	}
}

// A query reaches the Go worker running the step and returns its handler's answer.
func TestIntegrationQuery(t *testing.T) {
	url := os.Getenv("LOOM_URL")
	if url == "" {
		t.Skip("LOOM_URL is not set")
	}
	ctx := context.Background()
	app := NewClient(url, "app")
	release := make(chan struct{})
	worker := &Worker{Client: NewClient(url, "worker"), Name: fmt.Sprintf("goq-%d", time.Now().UnixNano()), Logger: quiet,
		Handlers: map[Operation]Handler{{"agent.research", "1"}: func(c *Context) (any, error) {
			c.OnQuery("progress", func(args json.RawMessage) (any, error) {
				return map[string]any{"stage": "drafting", "args": args}, nil
			})
			<-release // busy in-process until the test has asked
			return "done", nil
		}}}
	id := fmt.Sprintf("goq-%d", time.Now().UnixNano())
	var submitted struct {
		WorkflowID string `json:"workflow_id"`
	}
	if err := app.Post(ctx, "/v1/runs", map[string]any{"command_id": id, "workflow": "research", "version": "1",
		"host_run_id": id, "input": map[string]any{"mode": "go"}}, &submitted); err != nil {
		t.Fatal(err)
	}
	handled := make(chan struct{})
	go func() {
		defer close(handled)
		for i := 0; i < 100; i++ {
			if n, _ := worker.RunOnce(ctx); n > 0 {
				return
			}
			time.Sleep(100 * time.Millisecond)
		}
	}()
	var answer struct {
		Result struct {
			Stage string          `json:"stage"`
			Args  json.RawMessage `json:"args"`
		} `json:"result"`
	}
	deadline := time.Now().Add(30 * time.Second)
	for {
		err := app.Post(ctx, "/v1/runs/"+submitted.WorkflowID+"/queries",
			map[string]any{"name": "progress", "args": map[string]any{"q": 1}, "timeout_ms": 3000}, &answer)
		if err == nil {
			break
		}
		if ErrorCode(err) != "query_unavailable" || time.Now().After(deadline) {
			t.Fatal(err)
		}
		time.Sleep(200 * time.Millisecond)
	}
	if answer.Result.Stage != "drafting" || string(answer.Result.Args) != `{"q":1}` {
		t.Fatalf("answer %+v", answer)
	}
	close(release)
	<-handled
}

// The kill demo in Go: a separate worker process journals plan and two
// searches, then dies without reporting. Once its lease lapses, a replacement
// finishes the run, and no recorded call is made again.
func TestIntegrationKilledWorkerIsReplaced(t *testing.T) {
	url := os.Getenv("LOOM_URL")
	if url == "" {
		t.Skip("LOOM_URL is not set")
	}
	if os.Getenv("LOOM_GO_DOOMED_WORKER") != "" {
		return // the helper process runs TestHelperDoomedWorker instead
	}
	ctx := context.Background()
	app := NewClient(url, "app")
	log := filepath.Join(t.TempDir(), "calls")

	id := fmt.Sprintf("go-kill-%d", time.Now().UnixNano())
	var submitted struct {
		WorkflowID string `json:"workflow_id"`
	}
	if err := app.Post(ctx, "/v1/runs", map[string]any{"command_id": id, "workflow": "research", "version": "1",
		"host_run_id": id, "input": map[string]any{"mode": "go-kill"}}, &submitted); err != nil {
		t.Fatal(err)
	}
	run := submitted.WorkflowID

	doomed := exec.Command(os.Args[0], "-test.run=^TestHelperDoomedWorker$")
	doomed.Env = append(os.Environ(), "LOOM_GO_DOOMED_WORKER=1", "LOOM_GO_CALL_LOG="+log)
	err := doomed.Run()
	var exit *exec.ExitError
	if !errors.As(err, &exit) || exit.ExitCode() != 3 {
		t.Fatalf("doomed worker: %v", err)
	}
	if got := calls(t, log); strings.Join(got, ",") != "plan,search/0,search/1" {
		t.Fatalf("before the crash: %v", got)
	}

	worker := &Worker{Client: NewClient(url, "worker"), Name: fmt.Sprintf("go-r-%d", time.Now().UnixNano()), Logger: quiet,
		Handlers: map[Operation]Handler{{"agent.research", "1"}: killDemo(log, false)}}
	var done struct {
		Status string `json:"status"`
		Steps  []struct {
			Attempts []struct {
				Number int `json:"number"`
				Retry  *struct {
					Reason string `json:"reason"`
				} `json:"retry"`
			} `json:"attempts"`
		} `json:"steps"`
	}
	deadline := time.Now().Add(75 * time.Second) // the lease lapses within 30 s
	for time.Now().Before(deadline) && done.Status != "completed" {
		if _, err := worker.RunOnce(ctx); err != nil {
			t.Fatal(err)
		}
		if err := app.Get(ctx, "/v1/runs/"+run, &done); err != nil {
			t.Fatal(err)
		}
		time.Sleep(100 * time.Millisecond)
	}
	if done.Status != "completed" {
		t.Fatalf("run %s", done.Status)
	}
	if got := calls(t, log); strings.Join(got, ",") != "plan,search/0,search/1,answer" {
		t.Fatalf("calls %v", got)
	}
	first := done.Steps[0].Attempts[0]
	for _, a := range done.Steps[0].Attempts {
		if a.Number == 1 {
			first = a
		}
	}
	if first.Retry == nil || first.Retry.Reason != "worker_lost" {
		t.Fatalf("first attempt retry %+v", first.Retry)
	}
}

// Runs only as the helper process of TestIntegrationKilledWorkerIsReplaced.
func TestHelperDoomedWorker(t *testing.T) {
	if os.Getenv("LOOM_GO_DOOMED_WORKER") == "" {
		t.Skip("helper process only")
	}
	url := os.Getenv("LOOM_URL")
	worker := &Worker{Client: NewClient(url, "worker"), Name: "go-doomed", Logger: quiet,
		Handlers: map[Operation]Handler{{"agent.research", "1"}: killDemo(os.Getenv("LOOM_GO_CALL_LOG"), true)}}
	deadline := time.Now().Add(30 * time.Second)
	for time.Now().Before(deadline) {
		_, _ = worker.RunOnce(context.Background())
		time.Sleep(100 * time.Millisecond)
	}
	os.Exit(1) // the handler should have exited the process before this
}

// plan, two searches and an answer, each logged when it really runs. The
// doomed worker exits after the searches, as a killed process would.
func killDemo(log string, die bool) Handler {
	record := func(name string) {
		f, err := os.OpenFile(log, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o600)
		if err == nil {
			fmt.Fprintln(f, name)
			f.Close()
		}
	}
	return func(c *Context) (any, error) {
		for _, name := range []string{"plan", "search/0", "search/1"} {
			effect := ReadOnly
			if name == "plan" {
				effect = Billable
			}
			if _, err := Step(c, name, effect, func(StepInfo) (string, error) { record(name); return name, nil }); err != nil {
				return nil, err
			}
		}
		if die {
			os.Exit(3) // Loom only sees the lease lapse
		}
		answer, err := Step(c, "answer", Billable, func(StepInfo) (string, error) { record("answer"); return "42", nil })
		if err != nil {
			return nil, err
		}
		return map[string]any{"answer": answer}, nil
	}
}

func calls(t *testing.T, log string) []string {
	data, err := os.ReadFile(log)
	if err != nil {
		t.Fatal(err)
	}
	return strings.Fields(string(data))
}
