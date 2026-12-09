// Copyright (c) Abstract Machines
// SPDX-License-Identifier: Apache-2.0

// A codec endpoint for the Loom dashboard: the browser sends it the encrypted
// values on the page and shows what it returns, so keys and plaintext never reach
// Loom (the same split as a Temporal codec server).

const MAX_BODY_BYTES = 1048576;

/**
 * Create a Fetch API handler for `POST <path>/decode` with
 * `{ "values": [<encrypted values>] }`, answering `{ "values": [<decoded>] }` in
 * the same order. Plaintext values pass through unchanged.
 *
 *   codec        The `aesGcmCodec` (or any `{ decode }`) holding your keys.
 *   allowOrigin  The dashboard's origin (or a list); browsers from any other
 *                origin are refused. Credentials (cookies) are allowed, so the
 *                endpoint can sit behind your own sign-in.
 *   authorize    Optional `async (request) => boolean`, for example checking your
 *                session cookie or a header your proxy sets. Without it, anyone
 *                who can reach the endpoint can decrypt what they send it.
 *   maxValues    Values per request (default 64).
 *
 * Serve it with `toNodeHandler` or `toLambdaHandler`, or any Fetch API server.
 */
export function createCodecServer({ codec, allowOrigin, authorize, maxValues = 64 } = {}) {
  if (!codec || typeof codec.decode !== "function") throw new TypeError("createCodecServer needs a codec");
  const origins = [allowOrigin].flat().filter(Boolean);
  if (origins.length === 0) throw new TypeError("createCodecServer needs allowOrigin: the dashboard's origin");

  return async function handle(request) {
    const origin = request.headers.get("origin");
    const allowed = origin !== null && origins.includes(origin);
    const cors = allowed
      ? { "access-control-allow-origin": origin, "access-control-allow-credentials": "true", vary: "origin" }
      : { vary: "origin" };
    const reply = (status, body) =>
      new Response(body === undefined ? null : JSON.stringify(body), {
        status, headers: { ...cors, "content-type": "application/json", "cache-control": "no-store" },
      });

    if (request.method === "OPTIONS") {
      if (!allowed) return reply(403, { error: "origin_not_allowed" });
      return new Response(null, { status: 204, headers: { ...cors, "access-control-allow-methods": "POST",
        "access-control-allow-headers": "content-type", "access-control-max-age": "600" } });
    }
    if (!new URL(request.url).pathname.endsWith("/decode")) return reply(404, { error: "not_found" });
    if (request.method !== "POST") return reply(405, { error: "method_not_allowed" });
    // A browser on another origin is refused; a request without Origin is not a browser's.
    if (origin !== null && !allowed) return reply(403, { error: "origin_not_allowed" });
    if (authorize && !(await authorize(request))) return reply(401, { error: "unauthorized" });

    const text = await request.text();
    if (text.length > MAX_BODY_BYTES) return reply(413, { error: "request_too_large" });
    let values;
    try {
      ({ values } = JSON.parse(text));
    } catch {
      return reply(400, { error: "invalid_json" });
    }
    if (!Array.isArray(values) || values.length < 1 || values.length > maxValues) {
      return reply(400, { error: "invalid_values" });
    }
    try {
      return reply(200, { values: await Promise.all(values.map((v) => codec.decode(v))) });
    } catch {
      // Unknown key ID or tampered ciphertext: say which kind of failure, not why.
      return reply(422, { error: "decode_failed" });
    }
  };
}
