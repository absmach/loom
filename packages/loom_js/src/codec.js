// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// Payload encryption: an AES-256-GCM codec that SDKs apply to the values they send
// Loom (step inputs and results, outputs, child inputs, stream data) and to the
// values they read back, so Loom stores and serves only ciphertext. The same format
// is implemented by the Python and Go SDKs:
//
//   { "loom:encrypted": { v: 1, alg: "A256GCM", kid, iv, data } }   (base64url)
//
// Encryption is deterministic: the IV is an HMAC of the plaintext under a key
// derived from the master key, so a value encrypts the same on every attempt (Loom
// compares a step's input across attempts) and equal values look equal. The
// encryption key is derived separately. Keys are 32 bytes, named by `kid` for
// rotation: values encrypted under an older key still decrypt while it is listed.

const MARK = "loom:encrypted";
const te = new TextEncoder();
const td = new TextDecoder();

// base64url without padding, portable to browsers.
const b64 = (bytes) => btoa(String.fromCharCode(...bytes)).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
const unb64 = (text) => {
  const s = text.replace(/-/g, "+").replace(/_/g, "/");
  return Uint8Array.from(atob(s + "=".repeat((4 - (s.length % 4)) % 4)), (c) => c.charCodeAt(0));
};

function rawKey(key) {
  const bytes = typeof key === "string" ? unb64(key) : new Uint8Array(key);
  if (bytes.length !== 32) throw new TypeError("encryption keys are 32 bytes");
  return bytes;
}

async function derive(master, label) {
  const k = await crypto.subtle.importKey("raw", master, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]);
  return new Uint8Array(await crypto.subtle.sign("HMAC", k, te.encode(label)));
}

/** Is `value` an encrypted envelope? */
export function isEncrypted(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    && Object.keys(value).length === 1 && typeof value[MARK] === "object";
}

/**
 * An AES-256-GCM codec. `keys` maps key IDs to 32-byte keys (bytes or base64url);
 * `current` names the key new values are encrypted with.
 *
 *   const codec = aesGcmCodec({ keys: { "2026-11": process.env.LOOM_KEY }, current: "2026-11" });
 *   new Worker(client, handlers, { codec });  new Client(url, token, { codec });
 */
export function aesGcmCodec({ keys, current }) {
  if (!keys?.[current]) throw new TypeError("current must name one of keys");
  const cache = new Map();
  const material = (kid) => {
    if (!cache.has(kid)) {
      const master = rawKey(keys[kid]);
      cache.set(kid, (async () => {
        const [enc, iv] = await Promise.all([derive(master, "loom:enc:v1"), derive(master, "loom:iv:v1")]);
        return {
          enc: await crypto.subtle.importKey("raw", enc, "AES-GCM", false, ["encrypt", "decrypt"]),
          iv: await crypto.subtle.importKey("raw", iv, { name: "HMAC", hash: "SHA-256" }, false, ["sign"]),
        };
      })());
    }
    return cache.get(kid);
  };

  async function encode(value) {
    if (value === undefined || value === null || isEncrypted(value)) return value ?? null;
    const plain = te.encode(JSON.stringify(value));
    const { enc, iv: ivKey } = await material(current);
    const iv = new Uint8Array(await crypto.subtle.sign("HMAC", ivKey, plain)).slice(0, 12);
    const data = new Uint8Array(await crypto.subtle.encrypt({ name: "AES-GCM", iv }, enc, plain));
    return { [MARK]: { v: 1, alg: "A256GCM", kid: current, iv: b64(iv), data: b64(data) } };
  }

  async function decodeOne(value) {
    const { v, alg, kid, iv, data } = value[MARK];
    if (v !== 1 || alg !== "A256GCM") throw new Error(`unsupported encryption ${alg} v${v}`);
    if (!keys[kid]) throw new Error(`no key for kid ${kid}`);
    const { enc } = await material(kid);
    return JSON.parse(td.decode(await crypto.subtle.decrypt({ name: "AES-GCM", iv: unb64(iv) }, enc, unb64(data))));
  }

  /** Decrypt every envelope inside `value`; plaintext passes through. */
  async function decode(value) {
    if (isEncrypted(value)) return decodeOne(value);
    if (Array.isArray(value)) return Promise.all(value.map(decode));
    if (value !== null && typeof value === "object") {
      const entries = await Promise.all(Object.entries(value).map(async ([k, v]) => [k, await decode(v)]));
      return Object.fromEntries(entries);
    }
    return value;
  }

  return { encode, decode };
}

/** Codec that leaves values unchanged (the default). */
export const plainCodec = { encode: async (value) => value ?? null, decode: async (value) => value };

// Large payloads: values bigger than a threshold are kept in storage you provide
// and Loom holds only a reference, shared with the Python and Go SDKs:
//
//   { "loom:offloaded": { v: 1, sha256: <hex of the stored bytes>, size } }
//
// The stored bytes are the value's JSON with sorted keys, so a value always maps
// to the same reference (Loom compares a step's input across attempts).
const OFFLOADED = "loom:offloaded";

/** Is `value` an offloaded-value reference? */
export function isOffloaded(value) {
  return value !== null && typeof value === "object" && !Array.isArray(value)
    && Object.keys(value).length === 1 && typeof value[OFFLOADED] === "object" && value[OFFLOADED] !== null;
}

// JSON with object keys sorted, so equal values give equal bytes.
function canonical(value) {
  if (Array.isArray(value)) return `[${value.map((v) => canonical(v === undefined ? null : v)).join(",")}]`;
  if (value !== null && typeof value === "object") {
    const keys = Object.keys(value).filter((k) => value[k] !== undefined).sort();
    return `{${keys.map((k) => `${JSON.stringify(k)}:${canonical(value[k])}`).join(",")}}`;
  }
  return JSON.stringify(value) ?? "null";
}

async function sha256hex(bytes) {
  const digest = new Uint8Array(await crypto.subtle.digest("SHA-256", bytes));
  return [...digest].map((b) => b.toString(16).padStart(2, "0")).join("");
}

/**
 * Keeps values larger than `thresholdBytes` of JSON (default 16 KiB) in `store`
 * and sends Loom a small reference in their place; values read back are fetched,
 * checked against their SHA-256 and returned whole. `store` has `async put(key,
 * bytes)` and `async get(key) -> bytes` (fileBlobStore from "loom-sdk", or a few
 * lines around an S3 or GCS client). `inner`, such as aesGcmCodec, encodes first,
 * so with encryption the store holds only ciphertext.
 *
 *   const codec = offloadingCodec({ store: fileBlobStore("/mnt/blobs"), inner: aesGcmCodec(...) });
 */
export function offloadingCodec({ store, thresholdBytes = 16_384, inner = plainCodec, cacheEntries = 64 }) {
  if (!store || typeof store.put !== "function" || typeof store.get !== "function") {
    throw new TypeError("store needs put(key, bytes) and get(key)");
  }
  if (thresholdBytes < 256) throw new TypeError("thresholdBytes is at least 256");
  const cache = new Map();

  async function fetchRef(ref) {
    if (ref?.v !== 1 || typeof ref.sha256 !== "string") throw new Error(`unsupported offloaded value ${JSON.stringify(ref)}`);
    if (cache.has(ref.sha256)) return cache.get(ref.sha256);
    const bytes = new Uint8Array(await store.get(ref.sha256));
    if (bytes.length !== ref.size || (await sha256hex(bytes)) !== ref.sha256) {
      throw new Error(`offloaded value ${ref.sha256} does not match its digest`);
    }
    const value = JSON.parse(td.decode(bytes));
    remember(ref.sha256, value);
    return value;
  }

  function remember(sha256, value) {
    cache.delete(sha256);
    if (cache.size >= cacheEntries) cache.delete(cache.keys().next().value);
    cache.set(sha256, value);
  }

  async function resolve(value) {
    if (isOffloaded(value)) return resolve(await fetchRef(value[OFFLOADED]));
    if (Array.isArray(value)) return Promise.all(value.map(resolve));
    if (value !== null && typeof value === "object") {
      return Object.fromEntries(await Promise.all(Object.entries(value).map(async ([k, v]) => [k, await resolve(v)])));
    }
    return value;
  }

  return {
    async encode(value) {
      if (value === undefined || value === null || isOffloaded(value)) return value ?? null;
      const encoded = await inner.encode(value);
      const bytes = te.encode(canonical(encoded));
      if (bytes.length <= thresholdBytes) return encoded;
      const sha256 = await sha256hex(bytes);
      await store.put(sha256, bytes);
      // Reading it back right away (a step's recorded result) needs no fetch.
      remember(sha256, JSON.parse(td.decode(bytes)));
      return { [OFFLOADED]: { v: 1, sha256, size: bytes.length } };
    },
    async decode(value) {
      return resolve(await inner.decode(await resolve(value)));
    },
  };
}
