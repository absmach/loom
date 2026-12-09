// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Package loom is the Go worker SDK for the Loom workflow service: run handlers
// for remote operations and use the journal (Step, Sleep, Wait, Receive, Spawn,
// Join) so a later attempt reuses completed work instead of repeating it.
//
// It uses only the standard library.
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
	"time"
)

// Error is a request Loom answered with an error; Code is Loom's error code.
type Error struct {
	Status int
	Code   string
	Body   json.RawMessage
}

func (e *Error) Error() string { return fmt.Sprintf("loom returned %d: %s", e.Status, e.Code) }

// ErrorCode returns Loom's error code if err is (or wraps) an *Error, else "".
func ErrorCode(err error) string {
	var le *Error
	if errors.As(err, &le) {
		return le.Code
	}
	return ""
}

// ErrorStatus returns the HTTP status if err is (or wraps) an *Error, else 0.
func ErrorStatus(err error) int {
	var le *Error
	if errors.As(err, &le) {
		return le.Status
	}
	return 0
}

// Client is an authenticated JSON client for one Loom service URL. Every worker
// route replays exactly, so a request whose reply was lost is retried with the
// same body up to Retries times.
type Client struct {
	URL     string
	Token   func() string
	HTTP    *http.Client
	Retries int
	// Codec, when set, encrypts the inputs and values the run calls send and
	// decrypts the runs they read (payload encryption).
	Codec Codec
}

// NewClient returns a client with a fixed bearer token, a 10 s timeout and 3 retries.
func NewClient(url, token string) *Client {
	return &Client{URL: strings.TrimRight(url, "/"), Token: func() string { return token },
		HTTP: &http.Client{Timeout: 10 * time.Second}, Retries: 3}
}

// Post sends body as JSON and decodes the reply into out (when out is not nil).
func (c *Client) Post(ctx context.Context, path string, body, out any) error {
	return c.Do(ctx, http.MethodPost, path, body, out)
}

// Get decodes the reply of a GET into out.
func (c *Client) Get(ctx context.Context, path string, out any) error {
	return c.Do(ctx, http.MethodGet, path, nil, out)
}

var errNoReply = errors.New("loom: no reply")

// Do performs one request, retrying transport failures with backoff.
func (c *Client) Do(ctx context.Context, method, path string, body, out any) error {
	var data []byte
	if body != nil {
		var err error
		if data, err = json.Marshal(body); err != nil {
			return err
		}
	}
	var last error
	for attempt := 0; attempt <= c.Retries; attempt++ {
		if attempt > 0 {
			delay := time.Duration(200*(1<<(attempt-1))) * time.Millisecond
			if delay > 2*time.Second {
				delay = 2 * time.Second
			}
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(delay):
			}
		}
		req, err := http.NewRequestWithContext(ctx, method, c.URL+path, bytes.NewReader(data))
		if err != nil {
			return err
		}
		req.Header.Set("authorization", "Bearer "+c.Token())
		req.Header.Set("accept", "application/json")
		if body != nil {
			req.Header.Set("content-type", "application/json")
		}
		resp, err := c.HTTP.Do(req)
		if err != nil {
			if ctx.Err() != nil {
				return ctx.Err()
			}
			last = err
			continue
		}
		raw, err := io.ReadAll(resp.Body)
		resp.Body.Close()
		if err != nil {
			last = err
			continue
		}
		if resp.StatusCode >= 400 {
			var payload struct {
				Error struct {
					Code string `json:"code"`
				} `json:"error"`
			}
			_ = json.Unmarshal(raw, &payload)
			return &Error{Status: resp.StatusCode, Code: payload.Error.Code, Body: raw}
		}
		if out != nil && len(raw) > 0 {
			return json.Unmarshal(raw, out)
		}
		return nil
	}
	return fmt.Errorf("%w after %d attempts: %w", errNoReply, c.Retries+1, last)
}
