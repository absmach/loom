// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/url"
	"strconv"
	"time"
)

// Submission starts a run of a workflow the server serves. CommandID makes it
// idempotent: the same command returns the same run.
type Submission struct {
	CommandID string `json:"command_id"`
	Workflow  string `json:"workflow"`
	Version   string `json:"version"`
	// HostRunID defaults to CommandID.
	HostRunID string            `json:"host_run_id"`
	Input     any               `json:"input"`
	Priority  string            `json:"priority,omitempty"`
	Tags      []string          `json:"tags,omitempty"`
	Session   map[string]string `json:"session,omitempty"`
	// TTLMs cancels the run if it is still held this long after submission.
	TTLMs int64 `json:"ttl_ms,omitempty"`
	// IdempotencyWindowMs makes CommandID deduplicate only this long.
	IdempotencyWindowMs int64 `json:"idempotency_window_ms,omitempty"`
	// StartAtUnixMs or DelayMs start the run later.
	StartAtUnixMs int64 `json:"start_at_unix_ms,omitempty"`
	DelayMs       int64 `json:"delay_ms,omitempty"`
	// Breakpoints pause the run by itself (see SetBreakpoints).
	Breakpoints []Breakpoint `json:"breakpoints,omitempty"`
}

// Run is a run projection as the service returns it: status, steps, outputs and
// metadata. Status, ID and Revision read its most used fields.
type Run map[string]any

// Status is the run's status, such as "running" or "completed".
func (r Run) Status() string { s, _ := r["status"].(string); return s }

// ID is the run's workflow ID.
func (r Run) ID() string { s, _ := r["workflow_id"].(string); return s }

// Revision is the run's current revision, which commands that change it name.
func (r Run) Revision() int64 {
	switch v := r["revision"].(type) {
	case float64:
		return int64(v)
	case json.Number:
		n, _ := v.Int64()
		return n
	}
	return 0
}

// RunPage is one page of a run list.
type RunPage struct {
	Workflows  []Run          `json:"workflows"`
	NextCursor string         `json:"next_cursor"`
	HasMore    bool           `json:"has_more"`
	Aggregate  map[string]any `json:"aggregate"`
}

// ListOptions filter a run list. Order "created_desc" pages newest first with
// Cursor; Where holds search conditions on metadata or input.
type ListOptions struct {
	Status, Name, Tag, Search, Order, Cursor string
	Where                                    []map[string]any
	Limit                                    int
	CreatedFromUnixMs, CreatedBeforeUnixMs   int64
}

// BulkItem is one result of SubmitMany.
type BulkItem struct {
	CommandID  string          `json:"command_id"`
	Status     string          `json:"status"`
	WorkflowID string          `json:"workflow_id"`
	Error      json.RawMessage `json:"error"`
}

func escape(s string) string { return url.PathEscape(s) }

// lasting is a copy of the client whose requests may take d plus a margin, for
// calls that wait on the server (requests to a step, stream pages).
func (c *Client) lasting(d time.Duration) *Client {
	cp := *c
	base := c.HTTP
	if base == nil {
		base = http.DefaultClient
	}
	if base.Timeout != 0 && base.Timeout < d+5*time.Second {
		h := *base
		h.Timeout = d + 5*time.Second
		cp.HTTP = &h
	}
	return &cp
}

func (c *Client) encode(v any) (any, error) {
	if c.Codec == nil {
		return v, nil
	}
	return c.Codec.Encode(v)
}

// read decodes a reply, decrypting it when a Codec is set.
func (c *Client) read(ctx context.Context, path string, out any) error {
	var raw json.RawMessage
	if err := c.Get(ctx, path, &raw); err != nil {
		return err
	}
	if c.Codec != nil {
		var err error
		if raw, err = c.Codec.Decode(raw); err != nil {
			return err
		}
	}
	return json.Unmarshal(raw, out)
}

func (c *Client) submission(s Submission) (Submission, error) {
	if s.HostRunID == "" {
		s.HostRunID = s.CommandID
	}
	input, err := c.encode(s.Input)
	s.Input = input
	return s, err
}

// Submit starts a run and returns its workflow ID.
func (c *Client) Submit(ctx context.Context, s Submission) (string, error) {
	body, err := c.submission(s)
	if err != nil {
		return "", err
	}
	var reply struct {
		WorkflowID string `json:"workflow_id"`
	}
	err = c.Post(ctx, "/v1/runs", body, &reply)
	return reply.WorkflowID, err
}

// SubmitMany submits 1..100 runs; each is accepted or rejected independently.
func (c *Client) SubmitMany(ctx context.Context, runs []Submission) ([]BulkItem, error) {
	body := make([]Submission, len(runs))
	for i, s := range runs {
		var err error
		if body[i], err = c.submission(s); err != nil {
			return nil, err
		}
	}
	var reply struct {
		Runs []BulkItem `json:"runs"`
	}
	err := c.Post(ctx, "/v1/runs/bulk", map[string]any{"runs": body}, &reply)
	return reply.Runs, err
}

// GetRun reads a run.
func (c *Client) GetRun(ctx context.Context, id string) (Run, error) {
	var run Run
	err := c.read(ctx, "/v1/runs/"+escape(id), &run)
	return run, err
}

// ListRuns reads one page of runs.
func (c *Client) ListRuns(ctx context.Context, o ListOptions) (RunPage, error) {
	q := url.Values{}
	for k, v := range map[string]string{"status": o.Status, "name": o.Name, "tag": o.Tag,
		"search": o.Search, "order": o.Order, "cursor": o.Cursor} {
		if v != "" {
			q.Set(k, v)
		}
	}
	if o.Limit > 0 {
		q.Set("limit", strconv.Itoa(o.Limit))
	}
	if o.CreatedBeforeUnixMs > 0 {
		q.Set("created_from_unix_ms", strconv.FormatInt(o.CreatedFromUnixMs, 10))
		q.Set("created_before_unix_ms", strconv.FormatInt(o.CreatedBeforeUnixMs, 10))
	}
	if len(o.Where) > 0 {
		where, err := json.Marshal(o.Where)
		if err != nil {
			return RunPage{}, err
		}
		q.Set("where", string(where))
	}
	path := "/v1/runs"
	if len(q) > 0 {
		path += "?" + q.Encode()
	}
	var page RunPage
	err := c.read(ctx, path, &page)
	return page, err
}

// WaitFor reads the run until its status is one of statuses (by default a
// finished one) and returns it, or the context's error.
func (c *Client) WaitFor(ctx context.Context, id string, statuses ...string) (Run, error) {
	if len(statuses) == 0 {
		statuses = []string{"completed", "failed", "cancelled", "rejected"}
	}
	for {
		run, err := c.GetRun(ctx, id)
		if err != nil {
			return nil, err
		}
		for _, s := range statuses {
			if run.Status() == s {
				return run, nil
			}
		}
		select {
		case <-ctx.Done():
			return run, ctx.Err()
		case <-time.After(250 * time.Millisecond):
		}
	}
}

// Events reads one page of the run's events after a sequence.
func (c *Client) Events(ctx context.Context, id string, afterSequence int64, limit int) (map[string]any, error) {
	if limit <= 0 {
		limit = 100
	}
	var page map[string]any
	err := c.Get(ctx, fmt.Sprintf("/v1/runs/%s/events?after_sequence=%d&limit=%d", escape(id), afterSequence, limit), &page)
	return page, err
}

// Journal reads a journaled step's recorded entries.
func (c *Client) Journal(ctx context.Context, id, stepID string) (map[string]any, error) {
	var page map[string]any
	err := c.read(ctx, "/v1/runs/"+escape(id)+"/steps/"+escape(stepID)+"/journal", &page)
	return page, err
}

// revised sends a command at the run's current revision, reading it again if
// the run moved on before the command arrived (a step's own progress).
func (c *Client) revised(ctx context.Context, id, action string, body map[string]any) (map[string]any, error) {
	for attempt := 0; ; attempt++ {
		run, err := c.GetRun(ctx, id)
		if err != nil {
			return nil, err
		}
		body["expected_revision"] = run.Revision()
		var reply map[string]any
		err = c.Post(ctx, "/v1/runs/"+escape(id)+"/"+action, body, &reply)
		if ErrorCode(err) != "stale_revision" || attempt == 4 {
			return reply, err
		}
		select {
		case <-ctx.Done():
			return nil, ctx.Err()
		case <-time.After(time.Duration(50*(attempt+1)) * time.Millisecond):
		}
	}
}

// Cancel cancels a run at its current revision.
func (c *Client) Cancel(ctx context.Context, id, commandID, reason string) (map[string]any, error) {
	return c.revised(ctx, id, "cancel", map[string]any{"command_id": commandID, "reason": reason})
}

// Resume resumes a suspended run at its current revision.
func (c *Client) Resume(ctx context.Context, id, commandID string) (map[string]any, error) {
	return c.revised(ctx, id, "resume", map[string]any{"command_id": commandID})
}

// SignalOptions: Wait is how long a signal that comes before its step waits is
// held until the step does (default 10 s, at most 1 minute; a negative Wait answers
// at once). WaitKey names the journaled wait it is for, when code waits for the
// same signal more than once.
type SignalOptions struct {
	Wait    time.Duration
	WaitKey string
}

func (o SignalOptions) wait() time.Duration {
	switch {
	case o.Wait < 0:
		return 0
	case o.Wait == 0:
		return 10 * time.Second
	}
	return o.Wait
}

// held is the client for a request the server may hold for wait.
func (c *Client) held(wait time.Duration) *Client {
	if c.HTTP == nil || c.HTTP.Timeout == 0 || wait == 0 {
		return c
	}
	h, hc := *c, *c.HTTP
	hc.Timeout += wait
	h.HTTP = &hc
	return &h
}

// Signal delivers a signal to a step, at the run's current revision; one that comes
// before the step waits is held until it does (SignalOptions). Refusals
// (ErrorCode): signal_not_waiting (not waiting yet: try again later), wait_closed
// (the wait is over), workflow_not_active (the run is not active); each error
// body carries run_status, revision and step_status.
func (c *Client) Signal(ctx context.Context, id, stepID, signalName string, value any, commandID string, opts ...SignalOptions) (map[string]any, error) {
	var o SignalOptions
	if len(opts) > 0 {
		o = opts[0]
	}
	v, err := c.encode(value)
	if err != nil {
		return nil, err
	}
	body := map[string]any{"command_id": commandID, "step_id": stepID, "signal_name": signalName, "value": v,
		"wait_ms": o.wait().Milliseconds()}
	if o.WaitKey != "" {
		body["wait_key"] = o.WaitKey
	}
	return c.held(o.wait()).revised(ctx, id, "signals", body)
}

func (c *Client) command(ctx context.Context, path string, body any) (map[string]any, error) {
	var reply map[string]any
	err := c.Post(ctx, path, body, &reply)
	return reply, err
}

// Pause pauses a run: no new attempt starts and a running journaled step stops at its next call.
func (c *Client) Pause(ctx context.Context, id, commandID, reason string) (map[string]any, error) {
	return c.command(ctx, "/v1/runs/"+escape(id)+"/pause", map[string]any{"command_id": commandID, "reason": reason})
}

// Answer answers a question a journaled step asked with Context.Ask; key names
// the question ("" for the step's open one). The answer must satisfy its answer
// schema and is sent as is, not through the payload codec.
func (c *Client) Answer(ctx context.Context, id, stepID, key string, answer any, commandID string) (map[string]any, error) {
	body := map[string]any{"command_id": commandID, "step_id": stepID, "answer": answer}
	if key != "" {
		body["key"] = key
	}
	return c.command(ctx, "/v1/runs/"+escape(id)+"/answers", body)
}

// ScoreRun scores a run's result, in any status; scoreID deduplicates.
func (c *Client) ScoreRun(ctx context.Context, id, scoreID, name string, value float64, comment string) (map[string]any, error) {
	body := map[string]any{"score_id": scoreID, "name": name, "value": value}
	if comment != "" {
		body["comment"] = comment
	}
	return c.command(ctx, "/v1/runs/"+escape(id)+"/scores", body)
}

// ScoreRow is one workflow, worker build and score name's aggregate.
type ScoreRow struct {
	Workflow     string  `json:"workflow"`
	WorkerBuild  *string `json:"worker_build"`
	Name         string  `json:"name"`
	Count        int64   `json:"count"`
	Average      float64 `json:"average"`
	Min          float64 `json:"min"`
	Max          float64 `json:"max"`
	LastAtUnixMs int64   `json:"last_at_unix_ms"`
}

// ScoreSummary reads average scores, optionally for one workflow, worker
// build or score name (empty: all).
func (c *Client) ScoreSummary(ctx context.Context, workflow, workerBuild, name string) ([]ScoreRow, error) {
	q := url.Values{}
	for k, v := range map[string]string{"workflow": workflow, "worker_build": workerBuild, "name": name} {
		if v != "" {
			q.Set(k, v)
		}
	}
	path := "/v1/scores"
	if len(q) > 0 {
		path += "?" + q.Encode()
	}
	var reply struct {
		Scores []ScoreRow `json:"scores"`
	}
	err := c.read(ctx, path, &reply)
	return reply.Scores, err
}

// Breakpoint is where a run pauses by itself: before operation step StepID
// starts, or with KeyPrefix when journaled code in it begins a call whose key
// starts with KeyPrefix. A hit is used up.
type Breakpoint struct {
	StepID    string `json:"step_id"`
	KeyPrefix string `json:"key_prefix,omitempty"`
}

// SetBreakpoints replaces a run's breakpoints (none clears them).
func (c *Client) SetBreakpoints(ctx context.Context, id string, breakpoints []Breakpoint, commandID string) (map[string]any, error) {
	if breakpoints == nil {
		breakpoints = []Breakpoint{}
	}
	return c.command(ctx, "/v1/runs/"+escape(id)+"/breakpoints", map[string]any{"command_id": commandID, "breakpoints": breakpoints})
}

// RescheduleTimer moves the timer of a step that sleeps or waits to wakeAt
// (the zero time: now). It is clamped to between now and the run's deadline;
// the reply's deadline_unix_ms is the time set.
func (c *Client) RescheduleTimer(ctx context.Context, id, stepID string, wakeAt time.Time, reason, commandID string) (map[string]any, error) {
	body := map[string]any{"command_id": commandID, "step_id": stepID, "reason": reason}
	if wakeAt.IsZero() {
		body["delay_ms"] = 0
	} else {
		body["wake_at_unix_ms"] = wakeAt.UnixMilli()
	}
	return c.command(ctx, "/v1/runs/"+escape(id)+"/reschedule", body)
}

// ResolveStep completes (outcome "completed", with output) or skips (outcome
// "skipped") a step that waits with no attempt running; its dependents proceed.
// In a suspended run it states what happened to a step whose attempt is
// uncertain: "completed" (with output) or "failed". After the run ended, the
// same settles the step's uncertain attempt alone, releasing its
// outstanding-operation slot.
func (c *Client) ResolveStep(ctx context.Context, id, stepID, outcome string, output any, reason, commandID string) (map[string]any, error) {
	body := map[string]any{"command_id": commandID, "step_id": stepID, "outcome": outcome, "reason": reason}
	if outcome == "completed" {
		v, err := c.encode(output)
		if err != nil {
			return nil, err
		}
		body["output"] = v
	}
	return c.command(ctx, "/v1/runs/"+escape(id)+"/resolve-step", body)
}

// Unpause lets a paused run go on.
func (c *Client) Unpause(ctx context.Context, id, commandID, reason string) (map[string]any, error) {
	return c.command(ctx, "/v1/runs/"+escape(id)+"/unpause", map[string]any{"command_id": commandID, "reason": reason})
}

// Rewind runs a finished run again from stepID as a new run; options may set
// "journal" ("reuse" or "fresh"), "host_run_id", "step_inputs" and
// "allow_active" (also fork a run that is still active; see Fork).
func (c *Client) Rewind(ctx context.Context, id, stepID, commandID string, options map[string]any) (map[string]any, error) {
	body := map[string]any{"command_id": commandID, "step_id": stepID}
	for k, v := range options {
		body[k] = v
	}
	return c.command(ctx, "/v1/runs/"+escape(id)+"/rewind", body)
}

// Fork starts a new run from stepID of a run that may still be active: the steps
// before it are reused and the original goes on unchanged. Options are Rewind's;
// a step still running outside the forked part refuses it (step_still_running).
func (c *Client) Fork(ctx context.Context, id, stepID, commandID string, options map[string]any) (map[string]any, error) {
	body := map[string]any{"command_id": commandID, "step_id": stepID}
	for k, v := range options {
		body[k] = v
	}
	return c.command(ctx, "/v1/runs/"+escape(id)+"/fork", body)
}

// Replay runs a recorded run's definition again as a new run; a nil input keeps the original.
func (c *Client) Replay(ctx context.Context, id, commandID string, input any) (map[string]any, error) {
	body := map[string]any{"command_id": commandID}
	if input != nil {
		v, err := c.encode(input)
		if err != nil {
			return nil, err
		}
		body["input"] = v
	}
	return c.command(ctx, "/v1/runs/"+escape(id)+"/replay", body)
}

// SendMessage sends a message to a run's inbox; it queues until a step receives it.
func (c *Client) SendMessage(ctx context.Context, id, messageID string, value any) (map[string]any, error) {
	v, err := c.encode(value)
	if err != nil {
		return nil, err
	}
	return c.command(ctx, "/v1/runs/"+escape(id)+"/messages", map[string]any{"message_id": messageID, "value": v})
}

// StoredMemory is one key of the caller's scope's durable memory. Revision 0
// means the key is absent.
type StoredMemory struct {
	Store           string          `json:"store"`
	Key             string          `json:"key"`
	Value           json.RawMessage `json:"value"`
	Revision        int64           `json:"revision"`
	UpdatedAtUnixMs *int64          `json:"updated_at_unix_ms"`
	UpdatedBy       map[string]any  `json:"updated_by"`
}

// GetMemory reads one key of the caller's scope's durable memory.
func (c *Client) GetMemory(ctx context.Context, store, key string) (StoredMemory, error) {
	var m StoredMemory
	err := c.read(ctx, "/v1/memory/"+escape(store)+"/"+escape(key), &m)
	return m, err
}

// PutMemory writes one key of the caller's scope's durable memory. With
// ExpectedRevision (0: the key must not exist) a mismatch is a stale_revision
// error.
func (c *Client) PutMemory(ctx context.Context, store, key string, value any, opts *MemoryOptions) (map[string]any, error) {
	v, err := c.encode(value)
	if err != nil {
		return nil, err
	}
	body := map[string]any{"value": v}
	if opts != nil && opts.ExpectedRevision != nil {
		body["expected_revision"] = *opts.ExpectedRevision
	}
	if opts != nil && opts.TTL > 0 {
		body["ttl_ms"] = opts.TTL.Milliseconds()
	}
	return c.command(ctx, "/v1/memory/"+escape(store)+"/"+escape(key), body)
}

// ListMemory lists keys of one store of the caller's scope's durable memory,
// in key order: those starting with prefix, after the after cursor, at most
// limit (100 when 0).
func (c *Client) ListMemory(ctx context.Context, store, prefix, after string, limit int) (MemoryPage, error) {
	q := url.Values{}
	if prefix != "" {
		q.Set("prefix", prefix)
	}
	if after != "" {
		q.Set("after", after)
	}
	if limit > 0 {
		q.Set("limit", strconv.Itoa(limit))
	}
	path := "/v1/memory/" + escape(store)
	if len(q) > 0 {
		path += "?" + q.Encode()
	}
	var page MemoryPage
	err := c.read(ctx, path, &page)
	return page, err
}

// DeleteMemory deletes one key of the caller's scope's durable memory.
func (c *Client) DeleteMemory(ctx context.Context, store, key string, opts *MemoryOptions) (map[string]any, error) {
	body := map[string]any{}
	if opts != nil && opts.ExpectedRevision != nil {
		body["expected_revision"] = *opts.ExpectedRevision
	}
	return c.command(ctx, "/v1/memory/"+escape(store)+"/"+escape(key)+"/delete", body)
}

// MessageWithStart messages the active run of key, or starts one with s first.
func (c *Client) MessageWithStart(ctx context.Context, key, messageID string, value any, s Submission) (map[string]any, error) {
	body, err := c.submission(s)
	if err != nil {
		return nil, err
	}
	v, err := c.encode(value)
	if err != nil {
		return nil, err
	}
	return c.command(ctx, "/v1/runs/message-with-start", map[string]any{"key": key, "message_id": messageID,
		"value": v, "workflow": body.Workflow, "version": body.Version, "host_run_id": body.HostRunID, "input": body.Input})
}

// Query asks the code of the run's running step; nothing is recorded.
func (c *Client) Query(ctx context.Context, id, name string, args any) (json.RawMessage, error) {
	a, err := c.encode(args)
	if err != nil {
		return nil, err
	}
	var reply struct {
		Result json.RawMessage `json:"result"`
	}
	if err := c.Post(ctx, "/v1/runs/"+escape(id)+"/queries", map[string]any{"name": name, "args": a}, &reply); err != nil {
		return nil, err
	}
	if c.Codec != nil {
		return c.Codec.Decode(reply.Result)
	}
	return reply.Result, nil
}

// SendRequest sends a synchronous request to a step waiting in code and returns its response.
// A step not waiting for name yet gets it queued until its next wait for name; the
// call fails with request_not_accepted if the step finishes before delivery.
func (c *Client) SendRequest(ctx context.Context, id, stepID, name, requestID string, value any, timeout time.Duration) (json.RawMessage, error) {
	encoded, err := c.encode(value)
	if err != nil {
		return nil, err
	}
	var reply struct {
		Response json.RawMessage `json:"response"`
	}
	if err := c.lasting(timeout).Post(ctx, "/v1/runs/"+escape(id)+"/requests", map[string]any{"request_id": requestID,
		"step_id": stepID, "name": name, "value": encoded, "timeout_ms": timeout.Milliseconds()}, &reply); err != nil {
		return nil, err
	}
	if c.Codec != nil {
		return c.Codec.Decode(reply.Response)
	}
	return reply.Response, nil
}

// UpdateMetadata sets or deletes run metadata keys: {"op": "set", "key", "value"} or {"op": "delete", "key"}.
func (c *Client) UpdateMetadata(ctx context.Context, id string, updates []map[string]any) (map[string]any, error) {
	return c.command(ctx, "/v1/runs/"+escape(id)+"/metadata", map[string]any{"updates": updates})
}

// BulkSelect acts on the runs a search selects; body holds command_id, reason,
// operation, selection and the operation's options.
func (c *Client) BulkSelect(ctx context.Context, body map[string]any) (map[string]any, error) {
	return c.command(ctx, "/v1/bulk/select", body)
}

// BulkPreview says what BulkSelect would act on, without acting.
func (c *Client) BulkPreview(ctx context.Context, operation string, selection map[string]any) (map[string]any, error) {
	return c.command(ctx, "/v1/bulk/preview", map[string]any{"operation": operation, "selection": selection})
}

// BulkResult reads a bulk command's per-run results.
func (c *Client) BulkResult(ctx context.Context, commandID string) (map[string]any, error) {
	var reply map[string]any
	err := c.Get(ctx, "/v1/bulk-commands/"+escape(commandID), &reply)
	return reply, err
}

// CreateReadToken returns a token that reads only this run and its stream.
func (c *Client) CreateReadToken(ctx context.Context, id string, ttl time.Duration) (map[string]any, error) {
	body := map[string]any{}
	if ttl > 0 {
		body["ttl_seconds"] = int64(ttl.Seconds())
	}
	return c.command(ctx, "/v1/runs/"+escape(id)+"/read-tokens", body)
}

// CompleteWaitpoint delivers value to the step that created the waitpoint token,
// held until the step waits as a signal is (SignalOptions.Wait).
func (c *Client) CompleteWaitpoint(ctx context.Context, token string, value any, opts ...SignalOptions) (map[string]any, error) {
	var o SignalOptions
	if len(opts) > 0 {
		o = opts[0]
	}
	v, err := c.encode(value)
	if err != nil {
		return nil, err
	}
	return c.held(o.wait()).command(ctx, "/v1/waitpoints/"+escape(token),
		map[string]any{"value": v, "wait_ms": o.wait().Milliseconds()})
}

// PublishEvent publishes an event; eventID makes a resend harmless.
func (c *Client) PublishEvent(ctx context.Context, eventID, eventType string, payload any) (map[string]any, error) {
	return c.command(ctx, "/v1/events", map[string]any{"event_id": eventID, "type": eventType, "payload": payload})
}

// StreamPage is one page of a run's output stream.
type StreamPage struct {
	Entries []struct {
		Sequence int64           `json:"sequence"`
		Channel  string          `json:"channel"`
		Data     json.RawMessage `json:"data"`
		StepID   string          `json:"step_id"`
	} `json:"entries"`
	NextAfter int64 `json:"next_after"`
	Complete  bool  `json:"complete"`
}

// Stream reads the run's stream entries after a sequence, waiting up to wait
// for new ones; Complete is true once the run finished and nothing is left.
func (c *Client) Stream(ctx context.Context, id string, after int64, wait time.Duration) (StreamPage, error) {
	var page StreamPage
	err := c.lasting(wait).read(ctx, fmt.Sprintf("/v1/runs/%s/stream?after=%d&limit=100&wait_ms=%d", escape(id), after, wait.Milliseconds()), &page)
	return page, err
}
