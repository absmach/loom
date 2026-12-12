// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func testCodec(t *testing.T) *AESGCM {
	key := make([]byte, 32)
	for i := range key {
		key[i] = byte(i)
	}
	c, err := NewAESGCM(map[string][]byte{"k1": key}, "k1")
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func TestCodecMatchesTheSharedVector(t *testing.T) {
	v, err := testCodec(t).Encode(map[string]any{"a": 1, "s": "héllo"})
	if err != nil {
		t.Fatal(err)
	}
	raw, _ := json.Marshal(v)
	want := `{"loom:encrypted":{"v":1,"alg":"A256GCM","kid":"k1","iv":"SOA3gpswRfuVYk5L","data":"Ra9Ddbdc0SoDDzU_D5XUtfi2NcnPNV-pC3PysRfzAcexSKKb"}}`
	if string(raw) != want {
		t.Fatalf("got %s", raw)
	}
}

func TestEncryptedStepsReplayAndOutputs(t *testing.T) {
	f, client := setup(t)
	codec := testCodec(t)
	secret, _ := codec.Encode(map[string]any{"n": 20})
	f.envelope["input"] = map[string]any{"workflow": secret}
	f.discover = []Attempt{{WorkflowID: "w", AttemptID: "a1", Operation: "calc", OperationVersion: "1"}}
	runs := 0
	handler := func(c *Context) (any, error) {
		var input struct{ N int }
		if err := c.WorkflowInput(&input); err != nil {
			return nil, err
		}
		return Step(c, "add", ReadOnly, func(StepInfo) (int, error) { runs++; return input.N + 1, nil },
			StepOptions{Input: map[string]any{"n": input.N}})
	}
	w := &Worker{Client: client, Codec: codec, Logger: quiet, Handlers: map[Operation]Handler{{"calc", "1"}: handler}}
	if n, err := w.RunOnce(context.Background()); err != nil || n != 1 {
		t.Fatalf("ran %d, %v", n, err)
	}
	entry := f.entries["add"]
	for _, v := range []any{entry["input"], entry["result"], f.completed["output"]} {
		raw, _ := json.Marshal(v)
		if !isEncrypted(raw) {
			t.Fatalf("sent plaintext %s", raw)
		}
	}
	out, _ := json.Marshal(f.completed["output"])
	plain, err := codec.Decode(out)
	if err != nil || string(plain) != "21" {
		t.Fatalf("output %s, %v", plain, err)
	}
	// A second attempt replays the encrypted record and decrypts it.
	f.discover = []Attempt{{WorkflowID: "w", AttemptID: "a2", Operation: "calc", OperationVersion: "1"}}
	if _, err := w.RunOnce(context.Background()); err != nil || runs != 1 {
		t.Fatalf("runs %d, %v", runs, err)
	}
	// Loom's own reasons stay readable.
	failed := RunHandler(func(*Context) (any, error) { return nil, errors.New("x") }, attempt(t, client, "a3"), Hooks{}, quiet)
	if _, ok := failed["output"].(map[string]any)["reason"]; !ok {
		t.Fatalf("reason encrypted: %v", failed)
	}
	other, _ := NewAESGCM(map[string][]byte{"k2": make([]byte, 32)}, "k2")
	if _, err := other.Decode(out); err == nil || !strings.Contains(err.Error(), "no key for kid k1") {
		t.Fatalf("got %v", err)
	}
}

func TestRespondSendsTheAnswerThroughTheCodec(t *testing.T) {
	f, client := setup(t)
	codec := testCodec(t)
	f.pauses["q1"] = map[string]any{"state": "completed", "result": map[string]any{"q": "hi"}, "wait_outcome": "signalled"}
	f.discover = []Attempt{{WorkflowID: "w", AttemptID: "a1", Operation: "calc", OperationVersion: "1"}}
	handler := func(c *Context) (any, error) {
		value, ok, err := c.Wait("q1", "question", time.Minute)
		if err != nil || !ok {
			return nil, fmt.Errorf("wait %v %v", ok, err)
		}
		var q struct{ Q string }
		if err := json.Unmarshal(value, &q); err != nil {
			return nil, err
		}
		return "done", c.Respond("q1", map[string]any{"answer": strings.ToUpper(q.Q)})
	}
	w := &Worker{Client: client, Codec: codec, Logger: quiet, Handlers: map[Operation]Handler{{"calc", "1"}: handler}}
	if _, err := w.RunOnce(context.Background()); err != nil {
		t.Fatal(err)
	}
	body := f.bodies["journal_begin"]
	raw, _ := json.Marshal(body["input"])
	plain, err := codec.Decode(raw)
	if body["kind"] != "respond" || body["key"] != "q1" || !isEncrypted(raw) || err != nil || string(plain) != `{"answer":"HI"}` {
		t.Fatalf("respond %v (%s, %v)", body, plain, err)
	}
}

func TestSendRequestEncryptsTheValueAndDecryptsTheResponse(t *testing.T) {
	codec := testCodec(t)
	sealed, _ := codec.Encode(map[string]any{"answer": "HI"})
	var sent map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewDecoder(r.Body).Decode(&sent)
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{"response": sealed})
	}))
	defer srv.Close()
	app := NewClient(srv.URL, "app")
	app.Codec = codec
	got, err := app.SendRequest(context.Background(), "r", "agent", "question", "q-1", map[string]any{"q": "hi"}, time.Second)
	if err != nil || string(got) != `{"answer":"HI"}` {
		t.Fatalf("response %s, %v", got, err)
	}
	raw, _ := json.Marshal(sent["value"])
	if !isEncrypted(raw) || sent["request_id"] != "q-1" || sent["step_id"] != "agent" {
		t.Fatalf("sent %v", sent)
	}
}

func TestASignalIsHeldUntilItsStepWaits(t *testing.T) {
	var sent []map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		if r.Method == http.MethodGet {
			_ = json.NewEncoder(w).Encode(map[string]any{"revision": 7})
			return
		}
		var body map[string]any
		_ = json.NewDecoder(r.Body).Decode(&body)
		sent = append(sent, body)
		_ = json.NewEncoder(w).Encode(map[string]any{"accepted": true})
	}))
	defer srv.Close()
	app := NewClient(srv.URL, "app")
	ctx := context.Background()
	if _, err := app.Signal(ctx, "r", "a", "go", 1, "s1"); err != nil {
		t.Fatal(err)
	}
	if sent[0]["wait_ms"] != float64(10000) || sent[0]["expected_revision"] != float64(7) || sent[0]["wait_key"] != nil {
		t.Fatalf("sent %v", sent[0])
	}
	if _, err := app.Signal(ctx, "r", "a", "go", 1, "s2", SignalOptions{Wait: -1, WaitKey: "second"}); err != nil {
		t.Fatal(err)
	}
	if sent[1]["wait_ms"] != float64(0) || sent[1]["wait_key"] != "second" {
		t.Fatalf("sent %v", sent[1])
	}
	if _, err := app.CompleteWaitpoint(ctx, "tok", 1, SignalOptions{Wait: 2500 * time.Millisecond}); err != nil {
		t.Fatal(err)
	}
	if sent[2]["wait_ms"] != float64(2500) {
		t.Fatalf("sent %v", sent[2])
	}
	// A held request's HTTP timeout grows by the wait; the client's own does not.
	if held := app.held(5 * time.Second); held.HTTP.Timeout != 15*time.Second || app.HTTP.Timeout != 10*time.Second {
		t.Fatalf("timeouts %v, %v", held.HTTP.Timeout, app.HTTP.Timeout)
	}
}

func TestForkPostsToTheForkRoute(t *testing.T) {
	var path string
	var sent map[string]any
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		path = r.URL.EscapedPath()
		_ = json.NewDecoder(r.Body).Decode(&sent)
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"workflow_id":"f"}`))
	}))
	defer srv.Close()
	reply, err := NewClient(srv.URL, "app").Fork(context.Background(), "r/1", "b", "f1",
		map[string]any{"journal": "fresh"})
	if err != nil || reply["workflow_id"] != "f" || path != "/v1/runs/r%2F1/fork" ||
		sent["command_id"] != "f1" || sent["step_id"] != "b" || sent["journal"] != "fresh" {
		t.Fatalf("fork %v %v %s %v", reply, err, path, sent)
	}
}
