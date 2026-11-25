package loom

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"testing"
	"time"
)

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
