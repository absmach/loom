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

## Large payloads

Loom bounds what it stores: 64 KiB per journaled value, 1 MiB of results per step,
each step's `max_output_bytes`, and 128 KiB per API request. Agents often move far
more: documents, transcripts, retrieved context. The offloading codec keeps any
value larger than a threshold in storage you provide, and Loom holds a small
reference in its place:

```python
from loom_worker import FileBlobStore, OffloadingCodec

codec = OffloadingCodec(FileBlobStore("/mnt/loom-blobs"), threshold_bytes=16_384,
                        inner=AesGcmCodec(keys, current="2026-11"))   # inner is optional
worker = Worker(client, handlers, codec=codec)
app = Client(url, token, codec=codec)
```

```js
import { aesGcmCodec, fileBlobStore, offloadingCodec } from "loom-sdk";
const codec = offloadingCodec({ store: fileBlobStore("/mnt/loom-blobs"), inner: aesGcmCodec({ keys, current }) });
```

In Go: `&loom.OffloadingCodec{Store: loom.FileBlobStore{Dir: "/mnt/loom-blobs"}, Inner: aes}`.

- **Which values:** every value the codec handles (the table above) whose JSON is
  larger than the threshold (default 16 KiB, at least 256 bytes); smaller ones are
  sent as they are. Readers with the codec get the whole value back, so code sees
  no difference; a value of any size fits through Loom's limits.
- **The reference:** `{"loom:offloaded": {"v": 1, "sha256": "…", "size": n}}`. The
  stored bytes are the value's JSON with sorted keys, named by their SHA-256, so a
  value always gives the same reference (Loom compares a step's input across
  attempts, and replays match) and equal values are stored once. A fetched value
  that does not match its digest is refused. The three SDKs produce the same
  reference for the same value.
- **Storage:** anything with `put(key, bytes)` and `get(key)` (in Go, the `BlobStore`
  interface): `FileBlobStore` for one host or a shared filesystem, or a few lines
  around an S3, GCS or Azure client. Every worker and client that reads the values
  needs access. Loom never reads it; keep blobs at least as long as the runs and
  retained records that refer to them.
- **With encryption:** `inner` encodes first, so the store holds only ciphertext;
  without it, the store holds plaintext.
- **The dashboard** marks references like encrypted values: a [codec
  endpoint](#viewing-encrypted-data-in-the-dashboard) built with the offloading
  codec shows them in full.
- **What Loom cannot see:** like encrypted values, a reference hides the value from
  Loom's own checks (output and answer schemas, conditions, searches on input).
  Keep the small fields those read below the threshold, or check them in code.

