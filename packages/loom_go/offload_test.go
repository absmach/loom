// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The same value gives the same reference in every SDK.
const fixtureSHA = "2bcad76e88a4bbeddd5c0b30b05d7af0402012e3e61ca9baaf222300add9cee4"

func TestOffloadingCodecStoresLargeValuesAndChecksThem(t *testing.T) {
	dir := t.TempDir()
	c := &OffloadingCodec{Store: FileBlobStore{Dir: dir}, Threshold: 256}
	small, err := c.Encode(map[string]any{"small": 1})
	if raw, _ := json.Marshal(small); err != nil || string(raw) != `{"small":1}` {
		t.Fatalf("small %s %v", raw, err)
	}
	fixture := map[string]any{"text": strings.Repeat("x", 1000), "b": 1, "a": []any{1, 2}}
	ref, err := c.Encode(fixture)
	raw, _ := json.Marshal(ref)
	if err != nil || string(raw) != `{"loom:offloaded":{"sha256":"`+fixtureSHA+`","size":1027,"v":1}}` {
		t.Fatalf("ref %s %v", raw, err)
	}
	// A struct with the same fields gives the same reference; a reference passes through.
	type doc struct {
		Text string `json:"text"`
		B    int    `json:"b"`
		A    []int  `json:"a"`
	}
	same, _ := c.Encode(doc{Text: strings.Repeat("x", 1000), B: 1, A: []int{1, 2}})
	if again, _ := json.Marshal(same); string(again) != string(raw) {
		t.Fatalf("struct %s", again)
	}
	if through, _ := c.Encode(json.RawMessage(raw)); mustJSON(t, through) != string(raw) {
		t.Fatalf("passthrough %v", through)
	}
	out, err := c.Decode(json.RawMessage(`{"out":[` + string(raw) + `,2]}`))
	if err != nil || string(out) != `{"out":[{"a":[1,2],"b":1,"text":"`+strings.Repeat("x", 1000)+`"},2]}` {
		t.Fatalf("decode %s %v", out, err)
	}
	if err := os.WriteFile(filepath.Join(dir, fixtureSHA), []byte(`{"text":"tampered"}`), 0o644); err != nil {
		t.Fatal(err)
	}
	if _, err := (&OffloadingCodec{Store: FileBlobStore{Dir: dir}, Threshold: 256}).Decode(json.RawMessage(raw)); err == nil {
		t.Fatal("a changed blob was accepted")
	}
}

func TestOffloadingWithEncryptionStoresOnlyCiphertext(t *testing.T) {
	dir := t.TempDir()
	key := make([]byte, 32)
	for i := range key {
		key[i] = byte(i)
	}
	inner, err := NewAESGCM(map[string][]byte{"k1": key}, "k1")
	if err != nil {
		t.Fatal(err)
	}
	c := &OffloadingCodec{Store: FileBlobStore{Dir: dir}, Threshold: 256, Inner: inner}
	secret := map[string]any{"secret": strings.Repeat("card 4242 ", 100)}
	ref, err := c.Encode(secret)
	if err != nil {
		t.Fatal(err)
	}
	var probe map[string]map[string]any
	_ = json.Unmarshal([]byte(mustJSON(t, ref)), &probe)
	stored, err := os.ReadFile(filepath.Join(dir, probe["loom:offloaded"]["sha256"].(string)))
	if err != nil || !strings.Contains(string(stored), "loom:encrypted") || strings.Contains(string(stored), "4242") {
		t.Fatalf("stored %.80s %v", stored, err)
	}
	out, err := c.Decode(json.RawMessage(mustJSON(t, ref)))
	if err != nil || string(out) != mustJSON(t, secret) {
		t.Fatalf("decode %.80s %v", out, err)
	}
}

func mustJSON(t *testing.T, v any) string {
	t.Helper()
	raw, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return string(raw)
}
