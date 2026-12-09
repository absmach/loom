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
	"net/http"
	"strings"
	"sync"
)

// ReplayReport is what a replay check found. Status is "ok", "diverged" or
// "crashed"; Completed means the handler returned (or continued as a new run:
// Result is then {"continued_as": id}, the step's recorded output); StoppedAt
// is the key where the recording ended; Result is the handler's result and
// Error what it returned when it crashed.
type ReplayReport struct {
	Status      string       `json:"status"`
	Divergences []Divergence `json:"divergences"`
	Completed   bool         `json:"completed"`
	StoppedAt   string       `json:"stopped_at"`
	Requested   []string     `json:"requested"`
	Result      any          `json:"result"`
	Error       string       `json:"error,omitempty"`
	StepStatus  string       `json:"step_status"`
}

// Divergence is a journal request that differs from the recording: Reason is
// input_changed, kind_changed, effect_changed, not_recorded or not_requested;
// Recorded has the recorded kind and effect.
type Divergence struct {
	Key      string         `json:"key"`
	Reason   string         `json:"reason"`
	Recorded map[string]any `json:"recorded"`
}

// Replay runs handler's current code against step stepID of the recorded run
// runID, with no effects, before deploying a change to it. Every journal
// request it makes is answered from what the run recorded, normalized and
// digested by Loom as a real attempt's request would be; nothing runs for real
// and nothing is written. client needs read access to the run; codec, when not
// nil, is the payload codec the workers use.
func Replay(ctx context.Context, client *Client, runID, stepID string, handler Handler, codec Codec) (*ReplayReport, error) {
	base := "/v1/runs/" + escape(runID) + "/steps/" + escape(stepID)
	var bundle struct {
		StepStatus string          `json:"step_status"`
		Envelope   json.RawMessage `json:"envelope"`
	}
	if err := client.Get(ctx, base+"/replay", &bundle); err != nil {
		return nil, err
	}
	var ids struct {
		WorkflowID string `json:"workflow_id"`
		AttemptID  string `json:"attempt_id"`
	}
	if err := json.Unmarshal(bundle.Envelope, &ids); err != nil {
		return nil, err
	}
	t := &replayTransport{ctx: ctx, client: client, check: base + "/replay-check", requested: []string{}}
	fake := &Client{URL: "http://replay", Token: func() string { return "" }, HTTP: &http.Client{Transport: t}}
	c, err := NewContext(ctx, fake, map[string]string{"workflow_id": ids.WorkflowID, "attempt_id": ids.AttemptID,
		"claim_id": "replay"}, bundle.Envelope)
	if err != nil {
		return nil, err
	}
	if codec != nil {
		if err := c.UseCodec(codec); err != nil {
			return nil, err
		}
	}
	report := &ReplayReport{Status: "ok", Divergences: []Divergence{}, StepStatus: bundle.StepStatus}
	result, runErr := handler(c)
	t.mu.Lock()
	stop, requested, transportErr := t.stop, append([]string{}, t.requested...), t.err
	t.mu.Unlock()
	report.Requested = requested
	var failed *Failed
	var continued *ContinueAsNew
	switch {
	case transportErr != nil:
		return nil, transportErr
	case stop != nil && stop.Reason == "frontier":
		report.StoppedAt = stop.Key
		return report, nil
	case stop != nil:
		report.Status, report.Divergences, report.StoppedAt = "diverged", []Divergence{*stop.Divergence}, stop.Divergence.Key
		return report, nil
	case errors.As(runErr, &failed):
		result = map[string]any{"failed": failed.Output}
	// The step completes as the run continues, with this output.
	case errors.As(runErr, &continued):
		result = map[string]any{"continued_as": continued.WorkflowID}
	case runErr != nil:
		report.Status, report.Error = "crashed", runErr.Error()
		return report, nil
	}
	var done struct {
		Status      string       `json:"status"`
		Divergences []Divergence `json:"divergences"`
	}
	if err := client.Post(ctx, base+"/replay-check", map[string]any{"requested": requested, "done": true}, &done); err != nil {
		return nil, err
	}
	report.Status, report.Divergences, report.Completed, report.Result = done.Status, done.Divergences, true, result
	return report, nil
}

type replayStop struct {
	Reason     string      `json:"reason"`
	Key        string      `json:"key"`
	Divergence *Divergence `json:"divergence"`
}

// replayTransport stands in for Loom inside the replayed attempt: journal
// requests go to the run's replay check; stream and metadata writes are
// dropped. A stop ends every later request with a replay_stopped error.
type replayTransport struct {
	ctx       context.Context
	client    *Client
	check     string
	mu        sync.Mutex
	requested []string
	stop      *replayStop
	err       error
}

func (t *replayTransport) RoundTrip(r *http.Request) (*http.Response, error) {
	var body map[string]any
	if r.Body != nil {
		raw, _ := io.ReadAll(r.Body)
		_ = json.Unmarshal(raw, &body)
	}
	t.mu.Lock()
	defer t.mu.Unlock()
	if t.stop != nil || t.err != nil {
		return replayReply(r, 409, map[string]any{"error": map[string]any{"code": "replay_stopped"}})
	}
	switch strings.TrimPrefix(r.URL.Path, "/v1/worker/") {
	case "journal_begin":
		for _, k := range []string{"workflow_id", "attempt_id", "claim_id"} {
			delete(body, k)
		}
		var answer map[string]any
		if err := t.client.Post(t.ctx, t.check, map[string]any{"requested": t.requested, "request": body}, &answer); err != nil {
			// A child the step may not start, refused as a real attempt would be.
			switch code := ErrorCode(err); code {
			case "spawn_not_declared", "spawn_limit_reached", "child_depth_exceeded":
				return replayReply(r, 422, map[string]any{"error": map[string]any{"code": code}})
			}
			t.err = err
			return replayReply(r, 409, map[string]any{"error": map[string]any{"code": "replay_stopped"}})
		}
		if answer["state"] == "stop" {
			raw, _ := json.Marshal(answer)
			stop := &replayStop{}
			_ = json.Unmarshal(raw, stop)
			t.stop = stop
			return replayReply(r, 409, map[string]any{"error": map[string]any{"code": "replay_stopped"}})
		}
		t.requested = append(t.requested, fmt.Sprint(body["key"]))
		return replayReply(r, 200, answer)
	case "stream_emit":
		return replayReply(r, 200, map[string]any{"sequence": 0})
	case "metadata":
		return replayReply(r, 200, map[string]any{"metadata": map[string]any{}})
	default:
		key, _ := body["key"].(string)
		action := r.URL.Path[strings.LastIndex(r.URL.Path, "/")+1:]
		t.stop = &replayStop{Reason: "diverged", Key: key,
			Divergence: &Divergence{Key: key, Reason: "unexpected_" + action, Recorded: map[string]any{}}}
		return replayReply(r, 409, map[string]any{"error": map[string]any{"code": "replay_stopped"}})
	}
}

func replayReply(r *http.Request, status int, body any) (*http.Response, error) {
	raw, _ := json.Marshal(body)
	return &http.Response{StatusCode: status, Header: http.Header{"Content-Type": {"application/json"}},
		Body: io.NopCloser(bytes.NewReader(raw)), Request: r}, nil
}
