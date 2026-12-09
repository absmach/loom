// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"context"
	"errors"
	"net/url"
	"strconv"
	"time"
)

// Schedule describes a schedule to create: exactly one of Cron (in Timezone),
// Interval or Once (at StartAt, UTC). StartAt defaults to now, Timezone to
// UTC, Misfire to "skip" with MisfireGrace one minute; Overlap is "allow",
// "forbid", "buffer_one" or "cancel_other". Like every new schedule it starts
// paused unless Enabled (SetSchedule enables it later).
type Schedule struct {
	CommandID    string
	ScheduleID   string
	Workflow     string
	Version      string
	Input        any
	Cron         string
	Interval     time.Duration
	Once         bool
	Timezone     string
	StartAt      time.Time
	Misfire      string
	MisfireGrace time.Duration
	Overlap      string
	Enabled      bool
	Reason       string
}

// CreateSchedule creates a schedule; the same CommandID returns the same receipt.
func (c *Client) CreateSchedule(ctx context.Context, s Schedule) (map[string]any, error) {
	rules := 0
	for _, set := range []bool{s.Cron != "", s.Interval > 0, s.Once} {
		if set {
			rules++
		}
	}
	if rules != 1 {
		return nil, errors.New("loom: give exactly one of Cron, Interval and Once")
	}
	input, err := c.encode(s.Input)
	if err != nil {
		return nil, err
	}
	start := s.StartAt
	if start.IsZero() {
		start = time.Now()
	}
	body := map[string]any{"command_id": s.CommandID, "schedule_id": s.ScheduleID, "workflow": s.Workflow,
		"version": s.Version, "input": input, "reason": orDefault(s.Reason, "created by the Go client"),
		"timezone": orDefault(s.Timezone, "UTC"), "misfire": orDefault(s.Misfire, "skip"),
		"misfire_grace_ms": time.Minute.Milliseconds(), "enabled": s.Enabled, "start_at_unix_ms": start.UnixMilli()}
	if s.MisfireGrace > 0 {
		body["misfire_grace_ms"] = s.MisfireGrace.Milliseconds()
	}
	switch {
	case s.Cron != "":
		body["cron"] = s.Cron
	case s.Interval > 0:
		body["interval_ms"] = s.Interval.Milliseconds()
	default:
		body["once"] = true
	}
	if s.Overlap != "" {
		body["overlap"] = s.Overlap
	}
	return c.command(ctx, "/v1/schedules", body)
}

// Schedules is one page of the schedules this credential may read.
func (c *Client) Schedules(ctx context.Context, afterID string, limit int) (map[string]any, error) {
	q := url.Values{"limit": {strconv.Itoa(orLimit(limit))}}
	if afterID != "" {
		q.Set("after_id", afterID)
	}
	var out map[string]any
	return out, c.Get(ctx, "/v1/schedules?"+q.Encode(), &out)
}

// GetSchedule reads a schedule: its rule, enabled, revision and next due time.
func (c *Client) GetSchedule(ctx context.Context, id string) (map[string]any, error) {
	var out map[string]any
	return out, c.Get(ctx, "/v1/schedules/"+escape(id), &out)
}

// SetSchedule enables or pauses a schedule at its current revision.
func (c *Client) SetSchedule(ctx context.Context, id string, enabled bool, reason, commandID string) (map[string]any, error) {
	return c.revisedObject(ctx, "/v1/schedules/"+escape(id), "set",
		map[string]any{"command_id": commandID, "enabled": enabled, "reason": reason})
}

// TriggerSchedule starts one run of the schedule now, outside its rule.
func (c *Client) TriggerSchedule(ctx context.Context, id, reason, commandID string) (map[string]any, error) {
	return c.revisedObject(ctx, "/v1/schedules/"+escape(id), "trigger",
		map[string]any{"command_id": commandID, "reason": reason})
}

// BackfillSchedule runs every slot of the schedule in [from, before).
func (c *Client) BackfillSchedule(ctx context.Context, id string, from, before time.Time, reason, commandID string) (map[string]any, error) {
	return c.revisedObject(ctx, "/v1/schedules/"+escape(id), "backfill",
		map[string]any{"command_id": commandID, "start_at_unix_ms": from.UnixMilli(), "end_before_unix_ms": before.UnixMilli(), "reason": reason})
}

// ScheduleHistory is the schedule's occurrences after afterSequence.
func (c *Client) ScheduleHistory(ctx context.Context, id string, afterSequence int64, limit int) (map[string]any, error) {
	q := url.Values{"after_sequence": {strconv.FormatInt(afterSequence, 10)}, "limit": {strconv.Itoa(orLimit(limit))}}
	var out map[string]any
	return out, c.Get(ctx, "/v1/schedules/"+escape(id)+"/history?"+q.Encode(), &out)
}

// ScheduleResult is the receipt of an earlier schedule command.
func (c *Client) ScheduleResult(ctx context.Context, commandID string) (map[string]any, error) {
	var out map[string]any
	return out, c.Get(ctx, "/v1/schedule-commands/"+escape(commandID), &out)
}

// ScheduledRuns lists runs started by schedules (discovery query: limit, cursor, ...).
func (c *Client) ScheduledRuns(ctx context.Context, query url.Values) (map[string]any, error) {
	path := "/v1/scheduled-runs"
	if len(query) > 0 {
		path += "?" + query.Encode()
	}
	var out map[string]any
	return out, c.Get(ctx, path, &out)
}

// EventTrigger describes an event trigger to create: a run of Workflow for every
// published event of EventType whose payload matches every condition in Match
// (built with Equals, Where, AnyOf, AllOf). Batch ({"max_size", "timeout_ms",
// "key"}) starts one run per batch of events instead.
type EventTrigger struct {
	CommandID string
	TriggerID string
	EventType string
	Workflow  string
	Version   string
	Input     any
	Match     []Condition
	Batch     map[string]any
	Disabled  bool
	Reason    string
}

// CreateEventTrigger creates an event trigger; the same CommandID returns the same receipt.
func (c *Client) CreateEventTrigger(ctx context.Context, t EventTrigger) (map[string]any, error) {
	input, err := c.encode(t.Input)
	if err != nil {
		return nil, err
	}
	body := map[string]any{"command_id": t.CommandID, "trigger_id": t.TriggerID, "event_type": t.EventType,
		"workflow": t.Workflow, "version": t.Version, "input": input, "enabled": !t.Disabled,
		"reason": orDefault(t.Reason, "created by the Go client")}
	if len(t.Match) > 0 {
		body["filter"] = t.Match
	}
	if t.Batch != nil {
		body["batch"] = t.Batch
	}
	return c.command(ctx, "/v1/event-triggers", body)
}

// EventTriggers lists the event triggers this credential may read.
func (c *Client) EventTriggers(ctx context.Context) (map[string]any, error) {
	var out map[string]any
	return out, c.Get(ctx, "/v1/event-triggers", &out)
}

// GetEventTrigger reads an event trigger.
func (c *Client) GetEventTrigger(ctx context.Context, id string) (map[string]any, error) {
	var out map[string]any
	return out, c.Get(ctx, "/v1/event-triggers/"+escape(id), &out)
}

// SetEventTrigger enables or disables an event trigger at its current revision.
func (c *Client) SetEventTrigger(ctx context.Context, id string, enabled bool, reason, commandID string) (map[string]any, error) {
	return c.revisedObject(ctx, "/v1/event-triggers/"+escape(id), "set",
		map[string]any{"command_id": commandID, "enabled": enabled, "reason": reason})
}

// revisedObject sends a command on a schedule or trigger at its current
// revision, read again if another command moved it meanwhile.
func (c *Client) revisedObject(ctx context.Context, path, action string, body map[string]any) (map[string]any, error) {
	for attempt := 0; ; attempt++ {
		var current struct {
			Revision int64 `json:"revision"`
		}
		if err := c.Get(ctx, path, &current); err != nil {
			return nil, err
		}
		body["expected_revision"] = current.Revision
		reply, err := c.command(ctx, path+"/"+action, body)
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

func orDefault(v, fallback string) string {
	if v == "" {
		return fallback
	}
	return v
}

func orLimit(limit int) int {
	if limit <= 0 {
		return 100
	}
	return limit
}
