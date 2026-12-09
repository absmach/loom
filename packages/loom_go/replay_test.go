// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"testing"
)

// A step that continued as a new run replays as completed, with the output it
// recorded, not as a crash.
func TestAReplayedStepThatContinuedAsNewCompletes(t *testing.T) {
	var last map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch {
		case r.Method == http.MethodGet && strings.HasSuffix(r.URL.Path, "/replay"):
			_ = json.NewEncoder(w).Encode(map[string]any{
				"envelope":    map[string]any{"workflow_id": "w", "attempt_id": "a", "input": map[string]any{}},
				"step_status": "completed"})
		default:
			last = nil
			_ = json.NewDecoder(r.Body).Decode(&last)
			if last["done"] == true {
				_ = json.NewEncoder(w).Encode(map[string]any{"status": "ok", "divergences": []any{}})
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{"state": "completed",
				"result": map[string]any{"workflow_id": "wf-next"}})
		}
	}))
	defer srv.Close()
	report, err := Replay(context.Background(), NewClient(srv.URL, "app"), "w", "s",
		func(c *Context) (any, error) { return nil, c.ContinueAs(map[string]any{"turn": 2}) }, nil)
	if err != nil {
		t.Fatal(err)
	}
	want := map[string]any{"continued_as": "wf-next"}
	if report.Status != "ok" || !report.Completed || !reflect.DeepEqual(report.Result, want) {
		t.Fatalf("report %+v", report)
	}
	if !reflect.DeepEqual(report.Requested, []string{"loom:continue"}) || last["done"] != true {
		t.Fatalf("requested %v, last check %v", report.Requested, last)
	}
}

// A child the step may not start is refused in a replay as in a real attempt,
// and code that handles the refusal carries on.
func TestAReplayedSpawnIsRefusedAsInARealAttempt(t *testing.T) {
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.Method == http.MethodGet {
			_ = json.NewEncoder(w).Encode(map[string]any{
				"envelope":    map[string]any{"workflow_id": "w", "attempt_id": "a", "input": map[string]any{}},
				"step_status": "completed"})
			return
		}
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		if body["done"] == true {
			_ = json.NewEncoder(w).Encode(map[string]any{"status": "ok", "divergences": []any{}})
			return
		}
		w.WriteHeader(422)
		_ = json.NewEncoder(w).Encode(map[string]any{"error": map[string]any{"code": "spawn_limit_reached"}})
	}))
	defer srv.Close()
	report, err := Replay(context.Background(), NewClient(srv.URL, "app"), "w", "s",
		func(c *Context) (any, error) {
			_, err := c.Spawn("more", "kid", nil)
			return ErrorCode(err), nil
		}, nil)
	if err != nil {
		t.Fatal(err)
	}
	if report.Status != "ok" || !report.Completed || report.Result != "spawn_limit_reached" {
		t.Fatalf("report %+v", report)
	}
}
