# Payload encryption

Workers and applications can encrypt the data they give Loom, so that Loom stores
and serves only ciphertext, while the workflow machinery keeps working. The
JavaScript, Python and Go SDKs share one codec: AES-256-GCM with keys you hold. Loom
never sees the keys.

```js
import { Client, Worker, aesGcmCodec } from "loom-sdk";

const codec = aesGcmCodec({ keys: { "2026-11": process.env.LOOM_KEY_2026_11 }, current: "2026-11" });
const worker = new Worker(workerClient, handlers, { codec });        // also createPushHandler({ codec })
const app = new Client({ url, token, codec });                       // inputs out, results in
```

```python
from loom_worker import AesGcmCodec, Worker      # pip install "loom-worker[encryption]"
codec = AesGcmCodec({"2026-11": key_bytes}, current="2026-11")
worker = Worker(client, handlers, codec=codec)   # also PushHandler(..., codec=codec)
```

```go
codec, err := loom.NewAESGCM(map[string][]byte{"2026-11": key}, "2026-11")
worker := &loom.Worker{Client: client, Handlers: handlers, Codec: codec}
```

## What is encrypted

| Value | Encrypted by |
| --- | --- |
| Run input | The application: JavaScript `Client` with `codec` on `submit`/`submitMany`; elsewhere `codec.encode(input)` before submitting |
| Step input and recorded result (`step`) | The worker |
| Child and continue-as-new input | The worker |
| Attempt output (returned value, `Failed` output) | The worker |
| Stream data (`emit`, `log`) | The worker |
| Inbox messages and signal values | The application: JavaScript `sendMessage`/`signal`, Python `send_message` |

Workers decrypt what they read: the attempt's input (including earlier steps'
outputs), recorded step results, wait and receive values. The JavaScript client
decrypts runs it reads (`getRun`) and stream entries (`follow`); the Python client
decrypts `follow`. Any reader can call `codec.decode(value)`, which replaces every
encrypted value inside a JSON document and leaves plaintext unchanged, so encrypted
and plaintext values can be mixed during a rollout.

## What stays readable to Loom

Loom must read some data to run workflows, so the codec leaves it alone:

- Outputs Loom produces or interprets: `{"reason": "executor_failed"}`,
  `unresolved_effect`, `continued_as`, journal keys, effects and statuses.
- Event payloads (triggers and waits filter on them), run metadata, tags, step IDs,
  signal names and error codes.
- Values Loom evaluates: a definition's conditions, `cancel_on` matches and output
  checks cannot see inside encrypted values. Keep the fields they read in
  plaintext, or route on them in worker code instead.

## Viewing encrypted data in the dashboard

The dashboard stores and renders only ciphertext. To read it, run a **codec
endpoint**, a small service you own that holds the keys, and point the dashboard
at it; the browser sends it the encrypted values on the page and shows the
decrypted JSON in place, marked "Decrypted in this browser". Loom never sees keys
or plaintext: the request goes from the user's browser to your endpoint.

```js
import { aesGcmCodec, createCodecServer, toNodeHandler } from "loom-sdk";
import http from "node:http";

const codec = aesGcmCodec({ keys: { "2026-11": process.env.LOOM_KEY_2026_11 }, current: "2026-11" });
const handle = createCodecServer({
  codec,
  allowOrigin: "https://loom.example.com",            // the dashboard's origin
  authorize: async (request) => isSignedIn(request),    // your session check
});
http.createServer(toNodeHandler(handle)).listen(8787);  // or toLambdaHandler(handle)
```

```python
from loom_worker import AesGcmCodec, CodecServer
server = CodecServer(codec, "https://loom.example.com", authorize=lambda method, headers: signed_in(headers))
app = server.asgi                                       # or server.wsgi, server.lambda_handler
```

```go
http.Handle("/codec/", &loom.CodecServer{Codec: codec, AllowOrigins: []string{"https://loom.example.com"},
	Authorize: signedIn})
```

The protocol is `POST <endpoint>/decode` with `{"values": [...]}`, answered with
`{"values": [...]}` in the same order; plaintext passes through, at most 64 values
per request. The SDK endpoints refuse browsers from other origins, allow
credentials so the endpoint can sit behind your sign-in, and answer
`decode_failed` without detail for an unknown key or tampered value. **Always
pass `authorize`** (or put the endpoint behind your proxy's authentication):
anyone who can reach an open endpoint can decrypt what they send it.

Configure the endpoint on the dashboard mount
(`loom_dashboard "/loom", resolver: ..., codec: [endpoint: "https://codec.example.com/codec", credentials: :include]`),
or per browser under Settings › Appearance › Encrypted payloads. Decrypted values
are cached for the page only. If the endpoint fails, the values stay encrypted,
the block is flagged, and the dashboard retries after 30 seconds.

## The format

```json
{"loom:encrypted": {"v": 1, "alg": "A256GCM", "kid": "2026-11", "iv": "…", "data": "…"}}
```

`iv` and `data` (ciphertext and tag) are unpadded base64url. The plaintext is the
compact JSON of the value. Two keys are derived from each 32-byte master key with
HMAC-SHA-256: the AES key (`loom:enc:v1`) and an IV key (`loom:iv:v1`). The IV is
the first 12 bytes of an HMAC of the plaintext under the IV key.

Encryption is therefore deterministic: the same value under the same key gives the
same ciphertext. Loom needs this: it compares a step's input on every attempt with
the recorded one and refuses a changed input (`journal_divergence`). The cost is
that equal values are recognizable as equal. If that matters for a field, include a
unique value (such as an ID) in it.

## Keys

`keys` maps key IDs to 32-byte keys; `current` names the key for new values. To
rotate, add the new key, make it current in every worker and client, and keep the
old key listed until no unfinished run, retained record or stream you still read
holds values under it. A value under an unknown key fails to decrypt (`no key for
kid …`); a worker then reports the attempt `uncertain`.

Generate keys with a secure random source (`openssl rand -base64 32`, then convert
to base64url, or pass bytes) and keep them in your secret store, not in Loom.

Embedded Elixir operations run inside the Loom host and use no codec. Encrypt the
database and its backups at rest for those.
