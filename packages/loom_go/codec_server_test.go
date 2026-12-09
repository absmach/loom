// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestCodecServerDecodesForTheDashboardOriginOnly(t *testing.T) {
	codec := testCodec(t)
	sealed, err := codec.Encode(map[string]any{"a": 1, "s": "héllo"})
	if err != nil {
		t.Fatal(err)
	}
	signedIn := true
	server := &CodecServer{Codec: codec, AllowOrigins: []string{"https://loom.example.com"},
		Authorize: func(*http.Request) bool { return signedIn }}
	do := func(method, path, origin string, values ...any) *httptest.ResponseRecorder {
		body, _ := json.Marshal(map[string]any{"values": values})
		r := httptest.NewRequest(method, path, strings.NewReader(string(body)))
		if origin != "" {
			r.Header.Set("Origin", origin)
		}
		w := httptest.NewRecorder()
		server.ServeHTTP(w, r)
		return w
	}
	ok := do("POST", "/codec/decode", "https://loom.example.com", sealed, "plain")
	if ok.Code != 200 || ok.Header().Get("Access-Control-Allow-Origin") != "https://loom.example.com" {
		t.Fatalf("decode: %d %v", ok.Code, ok.Header())
	}
	var got struct{ Values []any }
	_ = json.Unmarshal(ok.Body.Bytes(), &got)
	if first, _ := got.Values[0].(map[string]any); first["s"] != "héllo" || got.Values[1] != "plain" {
		t.Fatalf("values: %s", ok.Body)
	}
	for _, c := range []struct {
		method, path, origin string
		want                 int
	}{
		{"OPTIONS", "/codec/decode", "https://loom.example.com", 204},
		{"OPTIONS", "/codec/decode", "https://evil.example", 403},
		{"POST", "/codec/decode", "https://evil.example", 403},
		{"POST", "/codec/encode", "https://loom.example.com", 404},
		{"GET", "/codec/decode", "https://loom.example.com", 405},
	} {
		if w := do(c.method, c.path, c.origin, sealed); w.Code != c.want {
			t.Errorf("%s %s from %s: %d, want %d", c.method, c.path, c.origin, w.Code, c.want)
		}
	}
	if w := do("POST", "/codec/decode", ""); w.Code != 400 {
		t.Errorf("no values: %d", w.Code)
	}
	tampered := map[string]any{"loom:encrypted": map[string]any{"v": 1, "alg": "A256GCM", "kid": "nope", "iv": "AAAA", "data": "AAAA"}}
	if w := do("POST", "/codec/decode", "", tampered); w.Code != 422 {
		t.Errorf("tampered: %d", w.Code)
	}
	signedIn = false
	if w := do("POST", "/codec/decode", "https://loom.example.com", sealed); w.Code != 401 {
		t.Errorf("signed out: %d", w.Code)
	}
}
