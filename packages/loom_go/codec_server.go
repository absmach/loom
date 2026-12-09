// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"encoding/json"
	"io"
	"net/http"
	"strings"
)

// CodecServer is a codec endpoint for the Loom dashboard: the browser sends it
// the encrypted values on the page and shows what it returns, so keys and
// plaintext never reach Loom (the same split as a Temporal codec server).
//
// POST <path>/decode with {"values": [...]} answers {"values": [...]} decoded, in
// order; plaintext passes through. Browsers from origins other than AllowOrigins
// (the dashboard's) are refused; credentials (cookies) are allowed, so the
// endpoint can sit behind your own sign-in. Authorize may refuse a request, for
// example by checking your session; without it, anyone who can reach the
// endpoint can decrypt what they send it.
type CodecServer struct {
	Codec        Codec
	AllowOrigins []string
	Authorize    func(*http.Request) bool
	MaxValues    int // default 64
}

const codecMaxBody = 1 << 20

func (s *CodecServer) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	origin := r.Header.Get("Origin")
	allowed := false
	for _, o := range s.AllowOrigins {
		allowed = allowed || (origin != "" && o == origin)
	}
	h := w.Header()
	h.Set("Vary", "Origin")
	if allowed {
		h.Set("Access-Control-Allow-Origin", origin)
		h.Set("Access-Control-Allow-Credentials", "true")
	}
	reply := func(status int, v any) {
		h.Set("Content-Type", "application/json")
		h.Set("Cache-Control", "no-store")
		w.WriteHeader(status)
		_ = json.NewEncoder(w).Encode(v)
	}
	fail := func(status int, code string) { reply(status, map[string]string{"error": code}) }

	if r.Method == http.MethodOptions {
		if !allowed {
			fail(http.StatusForbidden, "origin_not_allowed")
			return
		}
		h.Set("Access-Control-Allow-Methods", "POST")
		h.Set("Access-Control-Allow-Headers", "content-type")
		h.Set("Access-Control-Max-Age", "600")
		w.WriteHeader(http.StatusNoContent)
		return
	}
	switch {
	case !strings.HasSuffix(r.URL.Path, "/decode"):
		fail(http.StatusNotFound, "not_found")
		return
	case r.Method != http.MethodPost:
		fail(http.StatusMethodNotAllowed, "method_not_allowed")
		return
	case origin != "" && !allowed: // a browser on another origin
		fail(http.StatusForbidden, "origin_not_allowed")
		return
	case s.Authorize != nil && !s.Authorize(r):
		fail(http.StatusUnauthorized, "unauthorized")
		return
	}
	body, err := io.ReadAll(io.LimitReader(r.Body, codecMaxBody+1))
	if err != nil || len(body) > codecMaxBody {
		fail(http.StatusRequestEntityTooLarge, "request_too_large")
		return
	}
	var req struct {
		Values []json.RawMessage `json:"values"`
	}
	limit := s.MaxValues
	if limit <= 0 {
		limit = 64
	}
	if json.Unmarshal(body, &req) != nil || len(req.Values) < 1 || len(req.Values) > limit {
		fail(http.StatusBadRequest, "invalid_values")
		return
	}
	out := make([]json.RawMessage, len(req.Values))
	for i, v := range req.Values {
		if out[i], err = s.Codec.Decode(v); err != nil {
			// Unknown key ID or tampered ciphertext: say which kind of failure, not why.
			fail(http.StatusUnprocessableEntity, "decode_failed")
			return
		}
	}
	reply(http.StatusOK, map[string]any{"values": out})
}
