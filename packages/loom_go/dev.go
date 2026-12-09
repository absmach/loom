// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"context"
	"time"
)

// AdvanceTime moves a development server's virtual clock forward by d; every
// sleep, timeout and deadline that becomes due fires.
func (c *Client) AdvanceTime(ctx context.Context, d time.Duration) (map[string]any, error) {
	var out map[string]any
	return out, c.Post(ctx, "/v1/dev/time/advance", map[string]any{"ms": d.Milliseconds()}, &out)
}

// SkipTime jumps a development server's virtual clock to its next timer
// ("skipped" says whether there was one). With a workflowID, only while that run
// waits on time alone, so a wait for a signal, answer or approval is never timed
// out.
func (c *Client) SkipTime(ctx context.Context, workflowID string) (map[string]any, error) {
	body := map[string]any{}
	if workflowID != "" {
		body["workflow_id"] = workflowID
	}
	var out map[string]any
	return out, c.Post(ctx, "/v1/dev/time/skip", body, &out)
}

// InjectFault injects a fault on a development server, such as
// {"kind": "crash", "key": "charge", "at": "after_call"} (docs/testing-failures.md).
func (c *Client) InjectFault(ctx context.Context, fault map[string]any) (map[string]any, error) {
	var out map[string]any
	return out, c.Post(ctx, "/v1/dev/faults", fault, &out)
}

// Faults lists a development server's injected faults, with how often each fired.
func (c *Client) Faults(ctx context.Context) (map[string]any, error) {
	var out map[string]any
	return out, c.Get(ctx, "/v1/dev/faults", &out)
}

// ClearFaults removes every injected fault.
func (c *Client) ClearFaults(ctx context.Context) error {
	return c.Post(ctx, "/v1/dev/faults/clear", map[string]any{}, nil)
}
