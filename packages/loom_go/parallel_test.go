// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

func TestMapRunsItemsAsJournaledCallsConcurrentlyInOrder(t *testing.T) {
	f, client := setup(t)
	f.entries["double/1"] = map[string]any{"input": float64(2), "outcome": "completed", "result": float64(99)}
	c := attempt(t, client, "a1")
	var mu sync.Mutex
	running, peak := 0, 0
	out, err := Map(c, "double", ReadOnly, []int{1, 2, 3, 4, 5}, func(_ StepInfo, n int) (int, error) {
		mu.Lock()
		running++
		if running > peak {
			peak = running
		}
		mu.Unlock()
		time.Sleep(20 * time.Millisecond)
		mu.Lock()
		running--
		mu.Unlock()
		return n * 2, nil
	}, MapOptions{Concurrency: 2})
	if err != nil || len(out) != 5 || out[0] != 2 || out[1] != 99 || out[4] != 10 || peak != 2 {
		t.Fatalf("out %v err %v peak %d", out, err, peak)
	}
	if f.entries["double/3"]["input"] != float64(4) {
		t.Fatalf("item not recorded as input: %v", f.entries["double/3"])
	}
	res, err := Parallel(c, ReadOnly, map[string]func(StepInfo) (any, error){
		"x": func(StepInfo) (any, error) { return 1, nil },
		"y": func(StepInfo) (any, error) { return 2, nil },
	})
	// Results come back as Loom recorded them, as on a replay: numbers in any are float64.
	if err != nil || res["x"] != float64(1) || res["y"] != float64(2) {
		t.Fatalf("parallel %v %v", res, err)
	}
}

func TestMapReturnsTheFirstFailureAfterTheRestFinish(t *testing.T) {
	_, client := setup(t)
	c := attempt(t, client, "a1")
	var mu sync.Mutex
	var finished []int
	_, err := Map(c, "w", ReadOnly, []int{0, 1, 2, 3}, func(_ StepInfo, n int) (int, error) {
		if n == 1 || n == 3 {
			return 0, &StepFailure{Result: map[string]any{"bad": n}}
		}
		time.Sleep(10 * time.Millisecond)
		mu.Lock()
		finished = append(finished, n)
		mu.Unlock()
		return n, nil
	}, MapOptions{Concurrency: 4})
	var stepErr *StepError
	if !errors.As(err, &stepErr) || !strings.Contains(string(stepErr.Result), `"bad":1`) || len(finished) != 2 {
		t.Fatalf("err %v finished %v", err, finished)
	}
	if _, err := Map(c, "w", ReadOnly, []int{1}, func(StepInfo, int) (int, error) { return 0, nil }, MapOptions{Concurrency: 65}); err == nil {
		t.Fatal("concurrency 65 was accepted")
	}
}

func TestFanOutSpawnsOneChildPerInputAndJoinsThem(t *testing.T) {
	f, client := setup(t)
	f.pauses["f/0"] = map[string]any{"state": "completed", "result": map[string]any{"workflow_id": "c0"}}
	f.pauses["f/1"] = map[string]any{"state": "completed", "result": map[string]any{"workflow_id": "c1"}}
	f.pauses["f/join"] = map[string]any{"state": "completed", "result": map[string]any{
		"f/0": map[string]any{"status": "completed", "workflow_id": "c0", "output": 1},
		"f/1": map[string]any{"status": "completed", "workflow_id": "c1", "output": 2}}}
	c := attempt(t, client, "a1")
	kids, err := c.FanOut("f", "leaf", []any{map[string]any{"n": 1}, map[string]any{"n": 2}})
	if err != nil || len(kids) != 2 || string(kids[0].Output) != "1" || kids[1].WorkflowID != "c1" {
		t.Fatalf("kids %v %v", kids, err)
	}
	if keys := f.bodies["journal_begin"]["keys"]; len(keys.([]any)) != 2 {
		t.Fatalf("join keys %v", keys)
	}
}

func TestMapSettledAndFailFast(t *testing.T) {
	_, client := setup(t)
	c := attempt(t, client, "a1")
	work := func(_ StepInfo, n int) (int, error) {
		if n == 1 {
			return 0, &StepFailure{Result: map[string]any{"bad": n}}
		}
		return n * 10, nil
	}
	out, err := MapSettled(c, "s", ReadOnly, []int{0, 1, 2}, work)
	if err != nil || !out[0].OK || out[0].Value != 0 || out[1].Err == nil || !strings.Contains(string(out[1].Err.Result), `"bad":1`) || out[2].Value != 20 {
		t.Fatalf("settled %+v %v", out, err)
	}
	var started []int
	var mu sync.Mutex
	tracked := func(info StepInfo, n int) (int, error) {
		mu.Lock()
		started = append(started, n)
		mu.Unlock()
		return work(info, n)
	}
	out, err = MapSettled(c, "f", ReadOnly, []int{0, 1, 2, 3}, tracked, MapOptions{Concurrency: 1, FailFast: true})
	if err != nil || !out[2].Skipped || !out[3].Skipped || len(started) != 2 {
		t.Fatalf("fail fast %+v %v started %v", out, err, started)
	}
	if _, err := MapSettled(c, "z", ReadOnly, []int{0}, func(StepInfo, int) (int, error) { return 0, errors.New("bug") }); err == nil || err.Error() != "bug" {
		t.Fatalf("unrecorded error %v", err)
	}
	res, err := ParallelSettled(c, ReadOnly, map[string]func(StepInfo) (any, error){"a": func(StepInfo) (any, error) { return 1, nil }})
	if err != nil || !res["a"].OK || res["a"].Value != float64(1) {
		t.Fatalf("parallel settled %+v %v", res, err)
	}
}

func TestScheduleCommandsReadTheRevisionAndRetryAStaleOne(t *testing.T) {
	var mu sync.Mutex
	var bodies []map[string]any
	revision := 3
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		defer mu.Unlock()
		if r.Method == http.MethodGet {
			_ = json.NewEncoder(w).Encode(map[string]any{"revision": revision})
			revision++
			return
		}
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		bodies = append(bodies, body)
		if body["expected_revision"] == float64(3) {
			w.WriteHeader(409)
			_, _ = w.Write([]byte(`{"error":{"code":"stale_revision"}}`))
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"enabled": false})
	}))
	defer server.Close()
	client := NewClient(server.URL, "t")
	client.Retries = 0
	reply, err := client.SetSchedule(context.Background(), "nightly", false, "pause", "c1")
	if err != nil || reply["enabled"] != false || len(bodies) != 2 || bodies[1]["expected_revision"] != float64(4) {
		t.Fatalf("set %v %v %v", reply, err, bodies)
	}
	if _, err := client.CreateSchedule(context.Background(), Schedule{Cron: "x", Interval: time.Second}); err == nil {
		t.Fatal("two rules were accepted")
	}
}
