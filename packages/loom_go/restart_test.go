// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"
)

// Loom goes away while a call runs, for longer than one request retries.
func TestACallIsRecordedWhenLoomComesBackWithinTheLease(t *testing.T) {
	run := func(down time.Duration, leaseMs int) (calls int, completed []any, cancelled bool, err error) {
		var mu sync.Mutex
		var back time.Time
		failed := 0
		server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			mu.Lock()
			defer mu.Unlock()
			if time.Now().Before(back) {
				if failed++; failed%2 == 0 {
					panic(http.ErrAbortHandler) // No reply at all.
				}
				w.WriteHeader(http.StatusServiceUnavailable)
				return
			}
			var body map[string]any
			_ = json.NewDecoder(r.Body).Decode(&body)
			reply := map[string]any{"state": "completed", "lease_ms": leaseMs}
			switch {
			case strings.HasSuffix(r.URL.Path, "/claim"):
				reply["envelope"] = map[string]any{"operation": "op", "operation_version": "1"}
			case strings.HasSuffix(r.URL.Path, "/journal_begin"):
				reply = map[string]any{"state": "new", "idempotency_key": "k"}
			case strings.HasSuffix(r.URL.Path, "/complete"):
				completed = append(completed, body["output"])
			}
			_ = json.NewEncoder(w).Encode(reply)
		}))
		defer server.Close()
		client := NewClient(server.URL, "token")
		client.Retries = 0
		worker := &Worker{Client: client, Heartbeat: 300 * time.Millisecond, Handlers: map[Operation]Handler{
			{"op", "1"}: func(c *Context) (any, error) {
				defer func() { cancelled = c.Context().Err() != nil }()
				return Step(c, "pay", Billable, func(StepInfo) (string, error) {
					mu.Lock()
					defer mu.Unlock()
					calls++
					back = time.Now().Add(down)
					return "paid", nil
				})
			}}}
		worker.defaults()
		_, err = worker.Handle(context.Background(), Attempt{WorkflowID: "w", AttemptID: "a"})
		return
	}
	calls, completed, cancelled, err := run(time.Second, 3000)
	if calls != 1 || len(completed) != 1 || completed[0] != "paid" || cancelled || err != nil {
		t.Fatalf("calls %d, completed %v, cancelled %v, error %v", calls, completed, cancelled, err)
	}
	began := time.Now()
	if _, completed, _, err = run(30*time.Second, 800); err == nil || len(completed) != 0 {
		t.Fatalf("a lapsed lease: completed %v, error %v", completed, err)
	}
	if took := time.Since(began); took > 3*time.Second {
		t.Fatalf("gave up after %s", took)
	}
}
