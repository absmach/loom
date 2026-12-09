// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

package loom

import (
	"bytes"
	"crypto/aes"
	"crypto/cipher"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
)

// Codec encrypts the values an SDK sends Loom and decrypts the values it reads,
// so Loom stores and serves only ciphertext (payload encryption). Set it on the
// Worker; the Context applies it.
type Codec interface {
	// Encode returns the value to send in place of v.
	Encode(v any) (any, error)
	// Decode replaces every encrypted envelope inside raw with its plaintext.
	Decode(raw json.RawMessage) (json.RawMessage, error)
}

const encryptedMark = "loom:encrypted"

type envelope struct {
	V    int    `json:"v"`
	Alg  string `json:"alg"`
	Kid  string `json:"kid"`
	IV   string `json:"iv"`
	Data string `json:"data"`
}

// AESGCM is the AES-256-GCM codec shared with the JavaScript and Python SDKs:
//
//	{"loom:encrypted": {"v": 1, "alg": "A256GCM", "kid", "iv", "data"}}  (base64url)
//
// Encryption is deterministic: the IV is an HMAC of the plaintext under a key
// derived from the master key, so a value encrypts the same on every attempt
// (Loom compares a step's input across attempts) and equal values look equal.
type AESGCM struct {
	current string
	keys    map[string]aesKey
}

type aesKey struct {
	aead cipher.AEAD
	iv   []byte
}

// NewAESGCM builds the codec from 32-byte keys by key ID; current names the key
// new values are encrypted with. Older keys still decrypt while listed.
func NewAESGCM(keys map[string][]byte, current string) (*AESGCM, error) {
	if _, ok := keys[current]; !ok {
		return nil, errors.New("loom: current must name one of keys")
	}
	c := &AESGCM{current: current, keys: map[string]aesKey{}}
	for kid, master := range keys {
		if len(master) != 32 {
			return nil, errors.New("loom: encryption keys are 32 bytes")
		}
		block, err := aes.NewCipher(derive(master, "loom:enc:v1"))
		if err != nil {
			return nil, err
		}
		aead, err := cipher.NewGCM(block)
		if err != nil {
			return nil, err
		}
		c.keys[kid] = aesKey{aead: aead, iv: derive(master, "loom:iv:v1")}
	}
	return c, nil
}

func derive(key []byte, label string) []byte {
	m := hmac.New(sha256.New, key)
	m.Write([]byte(label))
	return m.Sum(nil)
}

// Encode encrypts v (nil and already encrypted values pass through).
func (c *AESGCM) Encode(v any) (any, error) {
	if v == nil {
		return nil, nil
	}
	plain, err := marshal(v)
	if err != nil {
		return nil, err
	}
	if plain == "null" || isEncrypted([]byte(plain)) {
		return json.RawMessage(plain), nil
	}
	k := c.keys[c.current]
	iv := derive(k.iv, plain)[:12]
	data := k.aead.Seal(nil, iv, []byte(plain), nil)
	return map[string]envelope{encryptedMark: {V: 1, Alg: "A256GCM", Kid: c.current,
		IV: base64.RawURLEncoding.EncodeToString(iv), Data: base64.RawURLEncoding.EncodeToString(data)}}, nil
}

// marshal encodes like JSON.stringify: no HTML escaping, no trailing newline.
func marshal(v any) (string, error) {
	var b bytes.Buffer
	enc := json.NewEncoder(&b)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return "", err
	}
	return string(bytes.TrimRight(b.Bytes(), "\n")), nil
}

func isEncrypted(raw []byte) bool {
	var probe map[string]json.RawMessage
	if json.Unmarshal(raw, &probe) != nil || len(probe) != 1 {
		return false
	}
	inner, ok := probe[encryptedMark]
	return ok && len(inner) > 0 && inner[0] == '{'
}

// Decode replaces every encrypted envelope inside raw with its plaintext.
func (c *AESGCM) Decode(raw json.RawMessage) (json.RawMessage, error) {
	if len(raw) == 0 || !bytes.Contains(raw, []byte(encryptedMark)) {
		return raw, nil
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	dec.UseNumber()
	var v any
	if err := dec.Decode(&v); err != nil {
		return nil, err
	}
	out, err := c.walk(v)
	if err != nil {
		return nil, err
	}
	s, err := marshal(out)
	return json.RawMessage(s), err
}

func (c *AESGCM) walk(v any) (any, error) {
	switch t := v.(type) {
	case map[string]any:
		if inner, ok := t[encryptedMark].(map[string]any); ok && len(t) == 1 {
			return c.open(inner)
		}
		for k, x := range t {
			y, err := c.walk(x)
			if err != nil {
				return nil, err
			}
			t[k] = y
		}
	case []any:
		for i, x := range t {
			y, err := c.walk(x)
			if err != nil {
				return nil, err
			}
			t[i] = y
		}
	}
	return v, nil
}

func (c *AESGCM) open(e map[string]any) (any, error) {
	if e["v"] != json.Number("1") || e["alg"] != "A256GCM" {
		return nil, fmt.Errorf("loom: unsupported encryption %v v%v", e["alg"], e["v"])
	}
	kid, _ := e["kid"].(string)
	k, ok := c.keys[kid]
	if !ok {
		return nil, fmt.Errorf("loom: no key for kid %s", kid)
	}
	ivText, _ := e["iv"].(string)
	dataText, _ := e["data"].(string)
	iv, err := base64.RawURLEncoding.DecodeString(ivText)
	if err != nil {
		return nil, err
	}
	data, err := base64.RawURLEncoding.DecodeString(dataText)
	if err != nil {
		return nil, err
	}
	plain, err := k.aead.Open(nil, iv, data, nil)
	if err != nil {
		return nil, err
	}
	dec := json.NewDecoder(bytes.NewReader(plain))
	dec.UseNumber()
	var v any
	return v, dec.Decode(&v)
}

// plainCodec leaves values unchanged.
type plainCodec struct{}

func (plainCodec) Encode(v any) (any, error)                           { return v, nil }
func (plainCodec) Decode(raw json.RawMessage) (json.RawMessage, error) { return raw, nil }
