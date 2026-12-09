// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package testkit

import (
	"context"
	"errors"
	"fmt"
	"os"
	"strings"
	"testing"
	"time"

	loom "github.com/absmach/loom/packages/loom_go"
)

// One handler, several behaviours chosen by the run's input (scripts/fixtures/test_kit).
func agent(c *loom.Context) (any, error) {
	var input struct{ Mode string }
	if err := c.WorkflowInput(&input); err != nil {
		return nil, err
	}
	switch input.Mode {
	case "sleepy":
		found, err := loom.Step(c, "search", loom.ReadOnly, func(loom.StepInfo) (map[string]any, error) {
			return map[string]any{"hits": 1}, nil
		})
		if err != nil {
			return nil, err
		}
		if err := c.Sleep("cool-down", 72*time.Hour); err != nil {
			return nil, err
		}
		sent, err := loom.Step(c, "send", loom.IdempotentMutation, func(loom.StepInfo) (string, error) { return "sent", nil })
		return map[string]any{"found": found, "sent": sent}, err
	case "ask":
		answer, answered, err := c.Ask("refund", map[string]any{"amount": 120}, map[string]any{"type": "object"}, 0)
		return map[string]any{"answered": answered, "answer": answer}, err
	case "charge":
		charge, err := loom.Step(c, "charge", loom.IdempotentMutation, func(info loom.StepInfo) (string, error) {
			return "charged:" + info.IdempotencyKey, nil
		})
		return map[string]any{"charge": charge}, err
	case "retry":
		value, err := loom.Step(c, "flaky", loom.ReadOnly, func(loom.StepInfo) (string, error) { return "live", nil },
			loom.StepOptions{Retry: &loom.RetryPolicy{MaxAttempts: 3, InitialDelay: time.Minute}, Wait: new(time.Duration)})
		var stepErr *loom.StepError
		if errors.As(err, &stepErr) {
			return map[string]any{"gave_up": strings.Contains(string(stepErr.Result), "retries_exhausted")}, nil
		}
		return map[string]any{"value": value}, err
	}
	return nil, fmt.Errorf("mode %q", input.Mode)
}

var handlers = map[loom.Operation]loom.Handler{{Name: "kit.agent", Version: "1"}: agent}

func env(t *testing.T) *Env {
	if os.Getenv("LOOM_DEV_URL") == "" {
		t.Skip("LOOM_DEV_URL is not set")
	}
	return New("")
}

func TestARunThatSleepsForDaysFinishesAtOnce(t *testing.T) {
	run, err := env(t).Run(context.Background(), "kit", "1", map[string]any{"mode": "sleepy"}, handlers, nil)
	if err != nil || run.Status() != "completed" {
		t.Fatalf("run %v %v", run, err)
	}
	if fmt.Sprint(run.Output()) != "map[found:map[hits:1] sent:sent]" || fmt.Sprint(run.Ran) != "map[search:1 send:1]" {
		t.Fatalf("output %v ran %v", run.Output(), run.Ran)
	}
}

func TestMocksReplaceCallsAndAreJournaled(t *testing.T) {
	ctx := context.Background()
	run, err := env(t).Run(ctx, "kit", "1", map[string]any{"mode": "sleepy"}, handlers,
		Mocks{"search": map[string]any{"hits": 9}, "send": func() (any, error) { return "mocked", nil }})
	if err != nil || fmt.Sprint(run.Output()) != "map[found:map[hits:9] sent:mocked]" || fmt.Sprint(run.Ran) != "map[search:0 send:0]" {
		t.Fatalf("output %v ran %v err %v", run.Output(), run.Ran, err)
	}
	entries, err := run.Journal(ctx, "agent")
	results := map[string]string{}
	for _, e := range entries {
		entry := e.(map[string]any)
		results[fmt.Sprint(entry["key"])] = fmt.Sprint(entry["result"])
	}
	if err != nil || results["search"] != "map[hits:9]" || results["send"] != "mocked" {
		t.Fatalf("journal %v %v", results, err)
	}
}

func TestARunWaitingForAnAnswerIsReturnedAndResumed(t *testing.T) {
	ctx := context.Background()
	run, err := env(t).Run(ctx, "kit", "1", map[string]any{"mode": "ask"}, handlers, nil)
	if err != nil || run.Status() != "waiting" || len(run.Questions()) != 1 {
		t.Fatalf("run %v %v", run.Status(), err)
	}
	if err := run.Resume(ctx, 5*time.Second); err != nil || run.Status() != "waiting" {
		t.Fatalf("resume %v %v", run.Status(), err)
	}
	if err := run.Answer(ctx, "agent", map[string]any{"approved": true}, ""); err != nil {
		t.Fatal(err)
	}
	if err := run.Resume(ctx, 10*time.Second); err != nil || run.Status() != "completed" ||
		fmt.Sprint(run.Output()) != "map[answer:map[approved:true] answered:true]" {
		t.Fatalf("answered %v %v %v", run.Status(), run.Output(), err)
	}
}

func TestACrashAfterTheCallRunsItAgainWithTheSameKey(t *testing.T) {
	ctx := context.Background()
	e := env(t)
	if _, err := e.Client.InjectFault(ctx, map[string]any{"kind": "crash", "key": "charge", "at": "after_call"}); err != nil {
		t.Fatal(err)
	}
	run, err := e.Run(ctx, "kit", "1", map[string]any{"mode": "charge"}, handlers, nil)
	if err != nil || run.Status() != "completed" || run.Ran["charge"] != 2 {
		t.Fatalf("run %v ran %v err %v", run.Status(), run.Ran, err)
	}
}

func TestAMockThatFailsDrivesTheCallRetryPolicy(t *testing.T) {
	ctx := context.Background()
	failures := 2
	run, err := env(t).Run(ctx, "kit", "1", map[string]any{"mode": "retry"}, handlers, Mocks{"flaky": func() (any, error) {
		if failures--; failures >= 0 {
			return nil, errors.New("down")
		}
		return "recovered", nil
	}})
	if err != nil || fmt.Sprint(run.Output()) != "map[value:recovered]" {
		t.Fatalf("run %v %v", run.Output(), err)
	}
	gaveUp, err := env(t).Run(ctx, "kit", "1", map[string]any{"mode": "retry"}, handlers, Mocks{"flaky": errors.New("down")})
	if err != nil || fmt.Sprint(gaveUp.Output()) != "map[gave_up:true]" {
		t.Fatalf("gave up %v %v", gaveUp.Output(), err)
	}
}
