// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"reflect"
	"strings"
	"sync"
	"testing"
	"time"
)

// fakeLoom serves the worker protocol with an in-memory journal: one attempt to
// discover, scripted pause replies, and the completion it receives.
type fakeLoom struct {
	mu      sync.Mutex
	entries map[string]map[string]any
	pauses  map[string]map[string]any // journal_begin replies for pause kinds, by key
	// commitReply, when set, answers every journal_commit.
	commitReply map[string]any
	// commitReplies answer the next journal_commits, in order, before commitReply.
	commitReplies []map[string]any
	// beginError, when set, refuses every journal_begin with this error code.
	beginError string
	// echo answers journal_commit with the recorded result, as Loom 0.5 does.
	echo      bool
	envelope  map[string]any
	completed map[string]any
	discover  []Attempt
	bodies    map[string]map[string]any // the last request body per worker action
}

func newFake() *fakeLoom {
	return &fakeLoom{entries: map[string]map[string]any{}, pauses: map[string]map[string]any{}, bodies: map[string]map[string]any{},
		envelope: map[string]any{"operation": "calc", "operation_version": "1", "generation": 1,
			"input": map[string]any{"workflow": map[string]any{"n": 20}}}}
}

func (f *fakeLoom) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	f.mu.Lock()
	defer f.mu.Unlock()
	var body map[string]any
	raw, _ := io.ReadAll(r.Body)
	_ = json.Unmarshal(raw, &body)
	reply := map[string]any{}
	f.bodies[strings.TrimPrefix(r.URL.Path, "/v1/worker/")] = body
	switch strings.TrimPrefix(r.URL.Path, "/v1/worker/") {
	case "discover":
		reply["attempts"] = f.discover
		f.discover = nil
	case "claim":
		reply["envelope"] = f.envelope
	case "complete":
		f.completed = body
	case "journal_begin":
		if f.beginError != "" {
			w.WriteHeader(409)
			_, _ = w.Write([]byte(`{"error":{"code":"` + f.beginError + `"}}`))
			return
		}
		key := body["key"].(string)
		if p, ok := f.pauses[key]; ok {
			reply = p
			break
		}
		if e, ok := f.entries[key]; ok {
			if !reflect.DeepEqual(e["input"], body["input"]) {
				w.WriteHeader(409)
				_, _ = w.Write([]byte(`{"error":{"code":"journal_divergence"}}`))
				return
			}
			reply = map[string]any{"state": e["outcome"], "result": e["result"]}
			break
		}
		f.entries[key] = map[string]any{"input": body["input"], "outcome": "open"}
		reply = map[string]any{"state": "new", "idempotency_key": "loom_" + key}
	case "metadata":
		reply["metadata"] = map[string]any{"echo": body["updates"]}
	case "journal_commit":
		e := f.entries[body["key"].(string)]
		e["outcome"], e["result"] = body["outcome"], body["result"]
		if body["outcome"] == "retry" {
			// The call stays open: the next begin runs it again.
			e["outcome"] = "new"
		}
		if len(f.commitReplies) > 0 {
			reply, f.commitReplies = f.commitReplies[0], f.commitReplies[1:]
		} else if f.commitReply != nil {
			reply = f.commitReply
		} else if f.echo {
			reply = map[string]any{"state": body["outcome"], "result": body["result"]}
		}
	}
	_ = json.NewEncoder(w).Encode(reply)
}

func setup(t *testing.T) (*fakeLoom, *Client) {
	f := newFake()
	server := httptest.NewServer(f)
	t.Cleanup(server.Close)
	return f, NewClient(server.URL, "worker")
}

func attempt(t *testing.T, client *Client, id string) *Context {
	raw, _ := json.Marshal(map[string]any{"operation": "calc", "operation_version": "1", "generation": 1,
		"input": map[string]any{"workflow": map[string]any{"n": 20}}})
	c, err := NewContext(context.Background(), client, map[string]string{"workflow_id": "w", "attempt_id": id,
		"claim_id": "c-" + id}, raw)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

var quiet = slog.New(slog.NewTextHandler(io.Discard, nil))

func TestStepRunsOnceAndReplaysItsResult(t *testing.T) {
	_, client := setup(t)
	calls := 0
	double := func(c *Context) (int, error) {
		return Step(c, "double", ReadOnly, func(s StepInfo) (int, error) {
			calls++
			if s.IdempotencyKey != "loom_double" {
				t.Errorf("idempotency key %q", s.IdempotencyKey)
			}
			return 42, nil
		}, StepOptions{Input: map[string]any{"n": 21}})
	}
	for _, id := range []string{"a1", "a2"} {
		if v, err := double(attempt(t, client, id)); err != nil || v != 42 {
			t.Fatalf("got %v, %v", v, err)
		}
	}
	if calls != 1 {
		t.Fatalf("step ran %d times", calls)
	}
}

func TestStepFailureIsRecordedAndDivergenceRefused(t *testing.T) {
	_, client := setup(t)
	fail := func(c *Context) error {
		_, err := Step(c, "charge", UncertainMutation, func(StepInfo) (any, error) {
			return nil, &StepFailure{Result: map[string]any{"declined": true}}
		})
		return err
	}
	for _, id := range []string{"a1", "a2"} {
		var se *StepError
		if err := fail(attempt(t, client, id)); !errors.As(err, &se) || string(se.Result) != `{"declined":true}` {
			t.Fatalf("got %v", err)
		}
	}
	_, err := Step(attempt(t, client, "a3"), "charge", UncertainMutation, func(StepInfo) (any, error) {
		return nil, nil
	}, StepOptions{Input: "changed"})
	if ErrorCode(err) != "journal_divergence" {
		t.Fatalf("got %v", err)
	}
}

func TestPausesYieldAndResume(t *testing.T) {
	f, client := setup(t)
	f.pauses["nap"] = map[string]any{"state": "yield"}
	f.pauses["m1"] = map[string]any{"state": "completed", "result": map[string]any{"message_id": "a",
		"sequence": 1, "value": "hi", "sent_at_unix_ms": 5}}
	f.pauses["m2"] = map[string]any{"state": "completed", "result": nil}

	c := attempt(t, client, "a1")
	// A handler that drops the Yield still ends the attempt as yielded.
	completion := RunHandler(func(c *Context) (any, error) { _ = c.Sleep("nap", time.Second); return "x", nil },
		c, Hooks{}, quiet)
	if completion.Outcome() != "yielded" || completion["receipt_ref"] != "loom:yield:nap" {
		t.Fatalf("got %v", completion)
	}
	c = attempt(t, client, "a2")
	m, err := c.Receive("m1", time.Minute)
	if err != nil || m.MessageID != "a" || string(m.Value) != `"hi"` {
		t.Fatalf("got %+v, %v", m, err)
	}
	if m, err := c.Receive("m2", 0); m != nil || err != nil {
		t.Fatalf("got %+v, %v", m, err)
	}
}

func TestAnAttemptLoomSaysIsLostIsAbandonedWithoutACompletion(t *testing.T) {
	f, client := setup(t)
	f.discover = []Attempt{{WorkflowID: "w", AttemptID: "a1", Operation: "calc", OperationVersion: "1"}}
	f.beginError = "lease_expired"
	w := &Worker{Client: client, Logger: quiet, Handlers: map[Operation]Handler{{"calc", "1"}: func(c *Context) (any, error) {
		return Step(c, "charge", IdempotentMutation, func(StepInfo) (int, error) { return 1, nil })
	}}}
	if n, err := w.RunOnce(context.Background()); err != nil || n != 1 {
		t.Fatalf("run %d %v", n, err)
	}
	if f.completed != nil {
		t.Fatalf("a lost attempt reported %v", f.completed)
	}
}

func TestWorkerRunsAnAttemptWithHooks(t *testing.T) {
	f, client := setup(t)
	f.discover = []Attempt{{WorkflowID: "w", AttemptID: "a1", Operation: "calc", OperationVersion: "1"}}
	var seen []string
	w := &Worker{Client: client, Logger: quiet, Handlers: map[Operation]Handler{{"calc", "1"}: func(c *Context) (any, error) {
		var input struct{ N int }
		if err := c.WorkflowInput(&input); err != nil {
			return nil, err
		}
		return Step(c, "add", ReadOnly, func(StepInfo) (int, error) { return input.N + 1, nil })
	}}, Hooks: Hooks{
		OnStart:   func(*Context) error { seen = append(seen, "start"); return nil },
		OnSuccess: func(_ *Context, out any) { seen = append(seen, "success") },
		OnComplete: func(*Context, Completion) {
			seen = append(seen, "complete")
			panic("ignored")
		},
		Middleware: []func(*Context, func() (any, error)) (any, error){
			func(c *Context, next func() (any, error)) (any, error) {
				seen = append(seen, "outer")
				return next()
			},
		},
	}}
	n, err := w.RunOnce(context.Background())
	if err != nil || n != 1 {
		t.Fatalf("ran %d, %v", n, err)
	}
	if f.completed["outcome"] != "completed" || f.completed["output"] != float64(21) || f.completed["claim_id"] != "go-a1" {
		t.Fatalf("completion %v", f.completed)
	}
	if strings.Join(seen, ",") != "outer,start,success,complete" {
		t.Fatalf("hooks %v", seen)
	}
}

func TestAPausedRunEndsTheAttemptAtACall(t *testing.T) {
	f, client := setup(t)
	f.pauses["charge"] = map[string]any{"state": "yield"}
	completion := RunHandler(func(c *Context) (any, error) {
		return Step(c, "charge", IdempotentMutation, func(StepInfo) (int, error) { t.Fatal("ran while paused"); return 0, nil })
	}, attempt(t, client, "a1"), Hooks{}, quiet)
	if completion["outcome"] != "yielded" {
		t.Fatalf("completion %v", completion)
	}
}

func TestARefusedOutputIsAStepError(t *testing.T) {
	f, client := setup(t)
	f.commitReply = map[string]any{"state": "failed", "result": map[string]any{"reason": "output_schema_mismatch"}}
	c := attempt(t, client, "a1")
	schema := map[string]any{"type": "object", "required": []any{"answer"}}
	_, err := Step(c, "ask", ReadOnly, func(StepInfo) (map[string]any, error) { return map[string]any{"answer": 1}, nil },
		StepOptions{OutputSchema: schema})
	var stepErr *StepError
	if !errors.As(err, &stepErr) || !strings.Contains(string(stepErr.Result), "output_schema_mismatch") {
		t.Fatalf("err %v", err)
	}
	if f.bodies["journal_begin"]["output_schema"] == nil {
		t.Fatalf("schema not sent: %v", f.bodies["journal_begin"])
	}
}

func TestWaitSendsItsSignalSchemaWhenGivenOne(t *testing.T) {
	f, client := setup(t)
	f.pauses["approval"] = map[string]any{"state": "completed", "result": map[string]any{"ok": true}}
	f.pauses["plain"] = map[string]any{"state": "completed", "result": 1}
	c := attempt(t, client, "a1")
	if _, ok, err := c.Wait("approval", "approved", time.Second, WaitOptions{Schema: map[string]any{"type": "object"}}); err != nil || !ok ||
		f.bodies["journal_begin"]["signal_schema"] == nil {
		t.Fatalf("wait %v %v %v", ok, err, f.bodies["journal_begin"])
	}
	if _, _, err := c.Wait("plain", "go", time.Second); err != nil || f.bodies["journal_begin"]["signal_schema"] != nil {
		t.Fatalf("plain %v %v", err, f.bodies["journal_begin"])
	}
}

func TestAskSendsTheQuestionAndReturnsTheAnswer(t *testing.T) {
	f, client := setup(t)
	f.pauses["refund"] = map[string]any{"state": "completed", "result": map[string]any{"ok": true}, "wait_outcome": "signalled"}
	f.pauses["note"] = map[string]any{"state": "completed", "result": nil, "wait_outcome": "timed_out"}
	c := attempt(t, client, "a1")
	answer, ok, err := c.Ask("refund", map[string]any{"amount": 5}, map[string]any{"type": "object"}, time.Second)
	body := f.bodies["journal_begin"]
	if err != nil || !ok || string(answer) != `{"ok":true}` || body["kind"] != "ask" || body["answer_schema"] == nil || body["timeout_ms"] != float64(1000) {
		t.Fatalf("ask %s %v %v body %v", answer, ok, err, body)
	}
	if _, ok, err := c.Ask("note", "Anything?", nil, 0); err != nil || ok {
		t.Fatalf("timeout %v %v", ok, err)
	}
	if body := f.bodies["journal_begin"]; body["answer_schema"] != nil || body["timeout_ms"] != float64(604800000) {
		t.Fatalf("defaults %v", body)
	}
}

func TestAFailedCallReportsHowLongTheProviderAskedToWait(t *testing.T) {
	f, client := setup(t)
	c := attempt(t, client, "a1")
	header := func(k, v string) time.Duration { h := http.Header{}; h.Set(k, v); return RetryAfter(h) }
	for i, test := range []struct {
		err  error
		want any
	}{
		{&Failed{Output: "429", RetryAfter: 1500 * time.Millisecond}, float64(1500)},
		{fmt.Errorf("model: %w", &Failed{RetryAfter: header("Retry-After", "30")}), float64(30_000)},
		{&Failed{RetryAfter: header("Retry-After-Ms", "1200")}, float64(1200)},
		{&Failed{RetryAfter: time.Microsecond}, float64(1)},
		{&Failed{RetryAfter: 48 * time.Hour}, float64(86_400_000)},
		{&Failed{RetryAfter: header("Retry-After", "soon")}, nil},
		{&Failed{RetryAfter: header("Retry-After", "-5")}, nil},
		{errors.New("down"), nil},
	} {
		f.commitReplies = []map[string]any{{"state": "retry", "retry_after_ms": 1}}
		runs := 0
		_, err := Step(c, fmt.Sprintf("call-%d", i), ReadOnly, func(StepInfo) (int, error) {
			if runs++; runs == 1 {
				return 0, test.err
			}
			if got := f.bodies["journal_commit"]["retry_after_ms"]; got != test.want {
				t.Errorf("%v: sent %v, want %v", test.err, got, test.want)
			}
			return 1, nil
		}, StepOptions{Retry: &RetryPolicy{MaxAttempts: 2}})
		if err != nil || runs != 2 {
			t.Fatalf("%v: err %v runs %d", test.err, err, runs)
		}
	}
	if d := header("Retry-After", time.Now().Add(time.Minute).UTC().Format(http.TimeFormat)); d < 55*time.Second || d > time.Minute {
		t.Fatalf("date %v", d)
	}
}

func TestStepRetriesByItsOwnPolicyUntilLoomSaysNo(t *testing.T) {
	f, client := setup(t)
	f.commitReplies = []map[string]any{{"state": "retry", "retry_after_ms": 1}, {"state": "retry", "retry_after_ms": 1},
		{"state": "failed", "result": map[string]any{"reason": "retries_exhausted", "tries": 3}}}
	c := attempt(t, client, "a1")
	runs := 0
	wait := 500 * time.Millisecond
	_, err := Step(c, "send", ReadOnly, func(StepInfo) (int, error) { runs++; return 0, errors.New("down") },
		StepOptions{Retry: &RetryPolicy{MaxAttempts: 3, InitialDelay: time.Millisecond}, Wait: &wait})
	var stepErr *StepError
	if !errors.As(err, &stepErr) || !strings.Contains(string(stepErr.Result), "retries_exhausted") || runs != 3 {
		t.Fatalf("err %v runs %d", err, runs)
	}
	begin := f.bodies["journal_begin"]
	if !reflect.DeepEqual(begin["retry"], map[string]any{"initial_delay_ms": float64(1), "max_attempts": float64(3)}) || begin["wait_ms"] != float64(500) {
		t.Fatalf("begin %v", begin)
	}
	if commit := f.bodies["journal_commit"]; commit["outcome"] != "retry" || commit["result"].(map[string]any)["message"] != "down" {
		t.Fatalf("commit %v", commit)
	}
	// A retried call that then succeeds is committed; a long backoff yields.
	f.commitReplies = []map[string]any{{"state": "retry", "retry_after_ms": 1}}
	again := 0
	v, err := Step(c, "ok", ReadOnly, func(StepInfo) (int, error) {
		if again++; again == 1 {
			return 0, errors.New("once")
		}
		return 7, nil
	}, StepOptions{Retry: &RetryPolicy{MaxAttempts: 2}})
	if err != nil || v != 7 || f.bodies["journal_commit"]["outcome"] != "completed" {
		t.Fatalf("ok %v %v", v, err)
	}
	f.commitReplies = []map[string]any{{"state": "yield"}}
	if _, err := Step(c, "slow", ReadOnly, func(StepInfo) (int, error) { return 0, errors.New("x") },
		StepOptions{Retry: &RetryPolicy{MaxAttempts: 2}}); !IsYield(err) || c.Yielded() != "slow" {
		t.Fatalf("slow %v", err)
	}
}

func TestInterceptCallsAnswersInPlaceOfTheCall(t *testing.T) {
	f, client := setup(t)
	c := attempt(t, client, "a1")
	var keys []string
	c.InterceptCalls(func(key string, call func() (any, error)) (any, error) {
		keys = append(keys, key)
		if key == "real" {
			return call()
		}
		return map[string]any{"N": 7}, nil
	})
	type out struct{ N int }
	mocked, err := Step(c, "mocked", ReadOnly, func(StepInfo) (out, error) { t.Fatal("ran"); return out{}, nil })
	if err != nil || mocked.N != 7 || fmt.Sprint(f.entries["mocked"]["result"]) != "map[N:7]" {
		t.Fatalf("mocked %v %v %v", mocked, err, f.entries["mocked"])
	}
	real, err := Step(c, "real", ReadOnly, func(StepInfo) (int, error) { return 3, nil })
	if err != nil || real != 3 || fmt.Sprint(keys) != "[mocked real]" {
		t.Fatalf("real %v %v %v", real, err, keys)
	}
}

func TestPatchedAsksForAPatchMarker(t *testing.T) {
	f, client := setup(t)
	f.pauses["patch:dedupe"] = map[string]any{"state": "completed", "result": true}
	f.pauses["patch:other"] = map[string]any{"state": "completed", "result": false}
	c := attempt(t, client, "a1")
	yes, err := c.Patched("dedupe")
	if err != nil || !yes || f.bodies["journal_begin"]["kind"] != "patch" {
		t.Fatalf("patched %v err %v body %v", yes, err, f.bodies["journal_begin"])
	}
	if no, err := c.Patched("other"); err != nil || no {
		t.Fatalf("other %v err %v", no, err)
	}
}

func TestSpawnDetachedAsksForATopLevelRun(t *testing.T) {
	f, client := setup(t)
	f.pauses["bg"] = map[string]any{"state": "completed", "result": map[string]any{"workflow_id": "w2"}}
	id, err := attempt(t, client, "a1").SpawnDetached("bg", "cleanup", map[string]any{"n": 1})
	if err != nil || id != "w2" || f.bodies["journal_begin"]["detached"] != true || f.bodies["journal_begin"]["kind"] != "spawn" {
		t.Fatalf("id %v err %v body %v", id, err, f.bodies["journal_begin"])
	}
	f.pauses["fg"] = f.pauses["bg"]
	if _, err := attempt(t, client, "a2").Spawn("fg", "cleanup", nil); err != nil || f.bodies["journal_begin"]["detached"] != nil {
		t.Fatalf("plain spawn sent %v (%v)", f.bodies["journal_begin"], err)
	}
}

func TestAnUnsettledEffectIsRecordedUncertainAndReturned(t *testing.T) {
	f, client := setup(t)
	f.pauses["send"] = map[string]any{"state": "unknown", "idempotency_key": "loom_k", "on_unresolved": "surface"}
	f.entries["send"] = map[string]any{"input": nil}
	c := attempt(t, client, "a1")
	ran := false
	_, err := Step(c, "send", UncertainMutation, func(StepInfo) (int, error) { ran = true; return 1, nil },
		StepOptions{Reconcile: func(string) (*Settlement, error) { return nil, nil }})
	var unsure *EffectUncertain
	var stepErr *StepError
	if !errors.As(err, &unsure) || !errors.As(err, &stepErr) || ran || unsure.IdempotencyKey != "loom_k" {
		t.Fatalf("err %v ran %v", err, ran)
	}
	if f.entries["send"]["outcome"] != "uncertain" {
		t.Fatalf("recorded %v", f.entries["send"])
	}
	// A later attempt gets it back; unhandled, it fails the step for good.
	delete(f.pauses, "send")
	completion := RunHandler(func(c *Context) (any, error) {
		return Step(c, "send", UncertainMutation, func(StepInfo) (int, error) { return 1, nil })
	}, attempt(t, client, "a2"), Hooks{}, quiet)
	output, _ := completion["output"].(map[string]any)
	if completion["outcome"] != "failed" || completion["retryable"] != false || output["reason"] != "outcome_unknown" {
		t.Fatalf("completion %v", completion)
	}
}

func TestBuildIDGoesWithDiscoveryAndClaims(t *testing.T) {
	f, client := setup(t)
	f.discover = []Attempt{{WorkflowID: "w", AttemptID: "a1", Operation: "calc", OperationVersion: "1"}}
	w := &Worker{Client: client, Logger: quiet, BuildID: "v7", Handlers: map[Operation]Handler{
		{"calc", "1"}: func(*Context) (any, error) { return nil, nil }}}
	if n, err := w.RunOnce(context.Background()); err != nil || n != 1 {
		t.Fatalf("ran %d, %v", n, err)
	}
	if f.bodies["discover"]["build_id"] != "v7" || f.bodies["claim"]["build_id"] != "v7" {
		t.Fatalf("bodies %v", f.bodies)
	}
	f.discover = []Attempt{{WorkflowID: "w", AttemptID: "a2", Operation: "calc", OperationVersion: "1"}}
	w.BuildID = ""
	if _, err := w.RunOnce(context.Background()); err != nil {
		t.Fatal(err)
	}
	if _, ok := f.bodies["claim"]["build_id"]; ok {
		t.Fatalf("unversioned claim %v", f.bodies["claim"])
	}
}

func TestOutcomesMapToCompletions(t *testing.T) {
	_, client := setup(t)
	no := false
	cases := map[string]struct {
		handler Handler
		want    Completion
	}{
		"failed": {func(*Context) (any, error) { return nil, &Failed{Output: "bad", Retryable: &no} },
			Completion{"outcome": "failed", "output": "bad", "receipt_ref": "loom-go:a", "retryable": false}},
		"error": {func(*Context) (any, error) { return nil, errors.New("boom") },
			Completion{"outcome": "uncertain", "output": map[string]any{"reason": "executor_failed"}, "receipt_ref": "loom-go:a"}},
		"panic": {func(*Context) (any, error) { panic("boom") },
			Completion{"outcome": "uncertain", "output": map[string]any{"reason": "executor_failed"}, "receipt_ref": "loom-go:a"}},
		"result": {func(*Context) (any, error) { return Result{Output: 1, ReceiptRef: "r"}, nil },
			Completion{"outcome": "completed", "output": 1, "receipt_ref": "r"}},
		"continued": {func(*Context) (any, error) { return nil, &ContinueAsNew{WorkflowID: "w2"} },
			Completion{"outcome": "completed", "output": map[string]any{"continued_as": "w2"}, "receipt_ref": "loom:continue:w2"}},
	}
	for name, tc := range cases {
		if got := RunHandler(tc.handler, attempt(t, client, "a"), Hooks{}, quiet); !reflect.DeepEqual(got, tc.want) {
			t.Errorf("%s: got %v", name, got)
		}
	}
}

func TestMetadataUpdatesKeepNullAndOmitDeleteValues(t *testing.T) {
	_, client := setup(t)
	got, err := attempt(t, client, "a").UpdateMetadata(
		MetadataUpdate{Op: "set", Key: "done", Value: nil}, MetadataUpdate{Op: "delete", Key: "phase"})
	if err != nil {
		t.Fatal(err)
	}
	// The fake echoes the updates it received.
	raw := got["echo"]
	if string(raw) != `[{"key":"done","op":"set","value":null},{"key":"phase","op":"delete"}]` {
		t.Fatalf("sent %s", raw)
	}
}

func TestTheWorkerRenewsAtLeastThreeTimesPerLease(t *testing.T) {
	for _, c := range []struct {
		lease int64
		want  time.Duration
	}{{30000, 10 * time.Second}, {3000, time.Second}, {0, 10 * time.Second}, {300, 250 * time.Millisecond}} {
		if got := renewEvery(10*time.Second, c.lease); got != c.want {
			t.Fatalf("lease %d: %v, want %v", c.lease, got, c.want)
		}
	}
}

func TestWhereBuildsAnyOperator(t *testing.T) {
	c := Where([]string{"total"}, "gte", 500)
	if c["gte"] != 500 || len(c) != 2 {
		t.Fatalf("condition %v", c)
	}
}

func TestRateLimitGrantsYieldsAndSettles(t *testing.T) {
	f, client := setup(t)
	f.pauses["tokens"] = map[string]any{"state": "completed", "result": map[string]any{"units": 3, "remaining": 7}}
	f.pauses["more"] = map[string]any{"state": "yield"}
	f.pauses["tokens:settle"] = map[string]any{"state": "completed", "result": map[string]any{"delta": -2}}

	c := attempt(t, client, "a1")
	grant, err := c.RateLimit("tokens", "tpm", RateLimitOptions{Units: 3, LimitKey: "u1"})
	if err != nil || grant != (RateLimitGrant{Units: 3, Remaining: 7}) {
		t.Fatalf("got %+v, %v", grant, err)
	}
	body := f.bodies["journal_begin"]
	if body["kind"] != "rate_limit" || body["limiter"] != "tpm" || body["limit_key"] != "u1" || body["units"] != float64(3) {
		t.Fatalf("sent %v", body)
	}
	delta, err := c.SettleRateLimit("tokens", 1)
	if err != nil || delta != -2 || f.bodies["journal_begin"]["acquired_key"] != "tokens" {
		t.Fatalf("got %v, %v (%v)", delta, err, f.bodies["journal_begin"])
	}
	var y *Yield
	if _, err := c.RateLimit("more", "tpm", RateLimitOptions{}); !errors.As(err, &y) || c.Yielded() != "more" {
		t.Fatalf("got %v", err)
	}
}

func TestListMemoryAndATTLPut(t *testing.T) {
	f, client := setup(t)
	f.pauses["page"] = map[string]any{"state": "completed", "result": map[string]any{
		"entries": []any{map[string]any{"key": "u1/a", "value": 1, "revision": 2}}, "next": "u1/a"}}
	f.pauses["save"] = map[string]any{"state": "completed", "result": map[string]any{"written": true, "revision": 3}}
	c := attempt(t, client, "a1")
	page, err := c.ListMemory("page", "notes", "u1/", "", 0)
	if err != nil || len(page.Entries) != 1 || page.Entries[0].Key != "u1/a" || page.Next == nil || *page.Next != "u1/a" {
		t.Fatalf("got %+v, %v", page, err)
	}
	if body := f.bodies["journal_begin"]; body["kind"] != "memory_list" || body["prefix"] != "u1/" || body["limit"] != float64(20) {
		t.Fatalf("sent %v", body)
	}
	if _, err := c.PutMemory("save", "session", "s1", 1, &MemoryOptions{TTL: time.Minute}); err != nil ||
		f.bodies["journal_begin"]["ttl_ms"] != float64(60000) {
		t.Fatalf("sent %v, %v", f.bodies["journal_begin"], err)
	}
}

func TestWaitAnySendsNamedBranches(t *testing.T) {
	f, client := setup(t)
	f.pauses["turn"] = map[string]any{"state": "completed", "wait_outcome": "signalled",
		"result": map[string]any{"name": "ok", "value": map[string]any{"by": "ana"}}}
	f.pauses["late"] = map[string]any{"state": "completed", "wait_outcome": "timed_out",
		"result": map[string]any{"name": "timeout", "value": nil}}
	c := attempt(t, client, "a1")
	fired, err := c.WaitAny("turn", time.Second, Branch{Name: "reply", Message: true},
		Branch{Name: "ok", Signal: "approved"}, Branch{Name: "paid", Event: "order.paid", Match: []Condition{Equals([]string{"order"}, "o1")}})
	if err != nil || fired.Name != "ok" || string(fired.Value) != `{"by":"ana"}` {
		t.Fatalf("got %+v %s, %v", fired, fired.Value, err)
	}
	body := f.bodies["journal_begin"]
	branches, _ := body["branches"].([]any)
	if body["kind"] != "wait_any" || len(branches) != 3 || branches[0].(map[string]any)["message"] != true ||
		branches[2].(map[string]any)["event"] != "order.paid" {
		t.Fatalf("sent %v", body)
	}
	if fired, err := c.WaitAny("late", time.Millisecond, Branch{Name: "ok", Signal: "approved"}); err != nil || fired.Name != "timeout" {
		t.Fatalf("got %+v, %v", fired, err)
	}
}

func TestUpdateMemoryReadsAgainAfterACompetingWrite(t *testing.T) {
	f, client := setup(t)
	f.pauses["visit:get:0"] = map[string]any{"state": "completed", "result": map[string]any{"value": map[string]any{"visits": 1}, "revision": 4}}
	f.pauses["visit:put:0"] = map[string]any{"state": "completed", "result": map[string]any{"written": false, "revision": 7}}
	f.pauses["visit:get:1"] = map[string]any{"state": "completed", "result": map[string]any{"value": map[string]any{"visits": 5}, "revision": 7}}
	f.pauses["visit:put:1"] = map[string]any{"state": "completed", "result": map[string]any{"written": true, "revision": 8}}
	c := attempt(t, client, "a1")
	seen := []int{}
	m, err := c.UpdateMemory("visit", "profiles", "u1", func(raw json.RawMessage) (any, error) {
		var v struct{ Visits int }
		if err := json.Unmarshal(raw, &v); err != nil {
			return nil, err
		}
		seen = append(seen, v.Visits)
		return map[string]any{"visits": v.Visits + 1}, nil
	}, 0)
	if err != nil || m.Revision != 8 || string(m.Value) != `{"visits":6}` || len(seen) != 2 || seen[1] != 5 {
		t.Fatalf("got %+v %s, %v, seen %v", m, m.Value, err, seen)
	}
	body := f.bodies["journal_begin"]
	if body["kind"] != "memory_put" || body["store"] != "profiles" || body["memory_key"] != "u1" || body["expected_revision"] != float64(7) {
		t.Fatalf("sent %v", body)
	}
}

func TestStepGuardedByACircuitBreaker(t *testing.T) {
	f, client := setup(t)
	f.pauses["held"] = map[string]any{"state": "yield"}
	c := attempt(t, client, "a1")
	if v, err := Step(c, "model", Billable, func(StepInfo) (int, error) { return 1, nil },
		StepOptions{CircuitBreaker: "openai"}); err != nil || v != 1 {
		t.Fatalf("got %v, %v", v, err)
	}
	ran := false
	var y *Yield
	if _, err := Step(c, "held", Billable, func(StepInfo) (int, error) { ran = true; return 1, nil },
		StepOptions{CircuitBreaker: "openai"}); !errors.As(err, &y) || ran || c.Yielded() != "held" {
		t.Fatalf("got %v (ran %v)", err, ran)
	}
	body := f.bodies["journal_begin"]
	if body["circuit_breaker"] != "openai" || body["wait_ms"] == nil {
		t.Fatalf("sent %v", body)
	}
}

func TestStepSendsItsSagaUndo(t *testing.T) {
	f, client := setup(t)
	c := attempt(t, client, "a1")
	if _, err := Step(c, "charge", IdempotentMutation, func(StepInfo) (int, error) { return 1, nil },
		StepOptions{Compensate: &Compensation{Operation: "payments.refund", Version: "1", Input: 5}}); err != nil {
		t.Fatal(err)
	}
	undo, _ := f.bodies["journal_begin"]["compensate"].(map[string]any)
	if undo["operation"] != "payments.refund" || undo["operation_version"] != "1" || undo["input"] != float64(5) {
		t.Fatalf("sent %v", f.bodies["journal_begin"])
	}
}

func TestStepSendsItsCacheRequest(t *testing.T) {
	f, client := setup(t)
	c := attempt(t, client, "a1")
	if _, err := Step(c, "model", Billable, func(StepInfo) (int, error) { return 1, nil },
		StepOptions{Input: "hi", Cache: &CacheOptions{TTL: time.Minute, Name: "answers"}}); err != nil {
		t.Fatal(err)
	}
	cache, _ := f.bodies["journal_begin"]["cache"].(map[string]any)
	if cache["ttl_ms"] != float64(60000) || cache["name"] != "answers" {
		t.Fatalf("sent %v", f.bodies["journal_begin"])
	}
}

// The first run decodes the result Loom recorded, as a replay does: a number in
// a map[string]any is a float64 both times, and raw JSON has Loom's key order.
func TestTheFirstRunSeesTheRecordedResult(t *testing.T) {
	f, client := setup(t)
	f.echo = true
	run := func(id string) (map[string]any, json.RawMessage) {
		c := attempt(t, client, id)
		m, err := Step(c, "m", ReadOnly, func(StepInfo) (map[string]any, error) { return map[string]any{"n": 1}, nil })
		if err != nil {
			t.Fatal(err)
		}
		raw, err := Step(c, "raw", ReadOnly, func(StepInfo) (json.RawMessage, error) {
			return json.RawMessage(`{"b": 1, "a": 2}`), nil
		})
		if err != nil {
			t.Fatal(err)
		}
		return m, raw
	}
	firstMap, firstRaw := run("a1")
	if _, ok := firstMap["n"].(float64); !ok {
		t.Fatalf("first run: %T, want float64 as on replay", firstMap["n"])
	}
	replayMap, replayRaw := run("a2")
	if !reflect.DeepEqual(firstMap, replayMap) || !bytes.Equal(firstRaw, replayRaw) {
		t.Fatalf("first %v %s, replay %v %s", firstMap, firstRaw, replayMap, replayRaw)
	}
	var failure *StepError
	c := attempt(t, client, "a3")
	_, err := Step(c, "f", ReadOnly, func(StepInfo) (int, error) { return 0, &StepFailure{Result: map[string]any{"n": 1}} })
	if !errors.As(err, &failure) || string(failure.Result) != `{"n":1}` {
		t.Fatalf("failure %v", err)
	}
}
