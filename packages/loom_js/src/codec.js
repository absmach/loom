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
