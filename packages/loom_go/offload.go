// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"bytes"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sync"
)

// Large payloads: values bigger than a threshold are kept in storage you provide
// and Loom holds only a reference, shared with the Python and JavaScript SDKs:
//
//	{"loom:offloaded": {"v": 1, "sha256": <hex of the stored bytes>, "size": n}}
//
// The stored bytes are the value's JSON with sorted keys, so a value always maps
// to the same reference (Loom compares a step's input across attempts).
const offloadedMark = "loom:offloaded"

// BlobStore keeps offloaded values: bytes by SHA-256 hex key.
type BlobStore interface {
	Put(key string, data []byte) error
	Get(key string) ([]byte, error)
}

// FileBlobStore keeps offloaded values as files named by their SHA-256 in Dir (a
// local or shared filesystem), written atomically.
type FileBlobStore struct{ Dir string }

var blobKey = regexp.MustCompile(`^[0-9a-f]{64}$`)

func (s FileBlobStore) path(key string) (string, error) {
	if !blobKey.MatchString(key) {
		return "", errors.New("loom: blob keys are SHA-256 hex digests")
	}
	return filepath.Join(s.Dir, key), nil
}

// Put stores data under key, once.
func (s FileBlobStore) Put(key string, data []byte) error {
	path, err := s.path(key)
	if err != nil {
		return err
	}
	if _, err := os.Stat(path); err == nil {
		return nil
	}
	if err := os.MkdirAll(s.Dir, 0o755); err != nil {
		return err
	}
	suffix := make([]byte, 8)
	_, _ = rand.Read(suffix)
	tmp := filepath.Join(s.Dir, ".blob-"+hex.EncodeToString(suffix))
	if err := os.WriteFile(tmp, data, 0o644); err != nil {
		return err
	}
	return os.Rename(tmp, path)
}

// Get reads the data stored under key.
func (s FileBlobStore) Get(key string) ([]byte, error) {
	path, err := s.path(key)
	if err != nil {
		return nil, err
	}
	return os.ReadFile(path)
}

// OffloadingCodec keeps values larger than Threshold bytes of JSON (zero: 16 KiB)
// in Store and sends Loom a small reference in their place; values read back are
// fetched, checked against their SHA-256 and returned whole. Inner, such as an
// AESGCM codec, encodes first, so with encryption the store holds only
// ciphertext. Use one codec value: it caches fetched values.
type OffloadingCodec struct {
	Store     BlobStore
	Threshold int
	Inner     Codec

	mu    sync.Mutex
	cache map[string]any
	order []string
}

func (c *OffloadingCodec) threshold() int {
	if c.Threshold <= 0 {
		return 16384
	}
	return c.Threshold
}

// Encode returns v, encoded by Inner, or a reference to it when it is large.
func (c *OffloadingCodec) Encode(v any) (any, error) {
	if v == nil {
		return nil, nil
	}
	if raw, err := marshal(v); err == nil && isOffloaded([]byte(raw)) {
		return json.RawMessage(raw), nil
	}
	encoded := v
	if c.Inner != nil {
		var err error
		if encoded, err = c.Inner.Encode(v); err != nil {
			return nil, err
		}
	}
	data, err := canonicalJSON(encoded)
	if err != nil {
		return nil, err
	}
	if len(data) <= c.threshold() {
		return json.RawMessage(data), nil
	}
	sum := sha256.Sum256(data)
	key := hex.EncodeToString(sum[:])
	if err := c.Store.Put(key, data); err != nil {
		return nil, err
	}
	// Reading it back right away (a step's recorded result) needs no fetch.
	if value, err := decodeNumbers(data); err == nil {
		c.remember(key, value)
	}
	return map[string]any{offloadedMark: map[string]any{"v": 1, "sha256": key, "size": len(data)}}, nil
}

// Decode fetches every offloaded value inside raw, then decodes with Inner.
func (c *OffloadingCodec) Decode(raw json.RawMessage) (json.RawMessage, error) {
	resolved, err := c.resolveRaw(raw)
	if err != nil || c.Inner == nil {
		return resolved, err
	}
	decoded, err := c.Inner.Decode(resolved)
	if err != nil {
		return nil, err
	}
	return c.resolveRaw(decoded)
}

func (c *OffloadingCodec) resolveRaw(raw json.RawMessage) (json.RawMessage, error) {
	if len(raw) == 0 || !bytes.Contains(raw, []byte(offloadedMark)) {
		return raw, nil
	}
	v, err := decodeNumbers(raw)
	if err != nil {
		return nil, err
	}
	out, err := c.resolve(v)
	if err != nil {
		return nil, err
	}
	s, err := marshal(out)
	return json.RawMessage(s), err
}

func (c *OffloadingCodec) resolve(v any) (any, error) {
	switch t := v.(type) {
	case map[string]any:
		if ref, ok := t[offloadedMark].(map[string]any); ok && len(t) == 1 {
			value, err := c.fetch(ref)
			if err != nil {
				return nil, err
			}
			return c.resolve(value)
		}
		for k, x := range t {
			y, err := c.resolve(x)
			if err != nil {
				return nil, err
			}
			t[k] = y
		}
	case []any:
		for i, x := range t {
			y, err := c.resolve(x)
			if err != nil {
				return nil, err
			}
			t[i] = y
		}
	}
	return v, nil
}

func (c *OffloadingCodec) fetch(ref map[string]any) (any, error) {
	key, _ := ref["sha256"].(string)
	if ref["v"] != json.Number("1") || key == "" {
		return nil, fmt.Errorf("loom: unsupported offloaded value %v", ref)
	}
	c.mu.Lock()
	cached, ok := c.cache[key]
	c.mu.Unlock()
	if ok {
		return cached, nil
	}
	data, err := c.Store.Get(key)
	if err != nil {
		return nil, err
	}
	sum := sha256.Sum256(data)
	if hex.EncodeToString(sum[:]) != key || json.Number(fmt.Sprint(len(data))) != ref["size"] {
		return nil, fmt.Errorf("loom: offloaded value %s does not match its digest", key)
	}
	value, err := decodeNumbers(data)
	if err != nil {
		return nil, err
	}
	c.remember(key, value)
	return value, nil
}

func (c *OffloadingCodec) remember(key string, value any) {
	c.mu.Lock()
	defer c.mu.Unlock()
	if c.cache == nil {
		c.cache = map[string]any{}
	}
	if _, ok := c.cache[key]; ok {
		c.cache[key] = value
		return
	}
	if len(c.order) >= 64 {
		delete(c.cache, c.order[0])
		c.order = c.order[1:]
	}
	c.cache[key], c.order = value, append(c.order, key)
}

// canonicalJSON encodes v with object keys sorted (Go sorts map keys; structs
// are turned into maps first), without HTML escaping.
func canonicalJSON(v any) ([]byte, error) {
	raw, err := marshal(v)
	if err != nil {
		return nil, err
	}
	generic, err := decodeNumbers([]byte(raw))
	if err != nil {
		return nil, err
	}
	s, err := marshal(generic)
	return []byte(s), err
}

func decodeNumbers(raw []byte) (any, error) {
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	var v any
	return v, dec.Decode(&v)
}

func isOffloaded(raw []byte) bool {
	var probe map[string]json.RawMessage
	if json.Unmarshal(raw, &probe) != nil || len(probe) != 1 {
		return false
	}
	inner, ok := probe[offloadedMark]
	return ok && len(inner) > 0 && inner[0] == '{'
}
