# Run remote operations in HTTP functions

Push endpoints let Loom run remote operations in serverless or HTTP functions
(Vercel, Cloudflare Workers, AWS Lambda, Cloud Run, any web server) with no worker
process polling. Loom invokes the function once per attempt, signed, and the
function answers with the result. This guide covers both sides. The protocol and
outcome table are in the [server reference](../packages/loom_server/README.md#push-endpoints).

## How it works

1. A run reaches a step whose operation is registered with `dispatch: :remote`.
2. The endpoint's dispatcher in Loom claims the attempt and POSTs it to your
   function, signed with the [Standard Webhooks](https://www.standardwebhooks.com/)
   scheme, with a short-lived token for that attempt only.
3. Your handler runs. Each `ctx.step` is recorded in Loom through that token.
4. The function answers with the completion, and the run continues.

If the platform kills the function, it times out, or it answers with an error, Loom
treats the attempt like a lost worker. For a **journaled** operation, the next
invocation replays every recorded step and continues, so completed model and tool
calls are not repeated. Register push operations as journaled and keep every effect
inside `ctx.step`. Near the platform's time limit, the SDKs pause before starting a
new step, and Loom invokes the function again at once, so long agents span several
invocations instead of being cut off mid-call.

## 1. Register the operation and endpoint in Loom

```elixir
operations: %{
  {"agent.research", "1"} =>
    %{module: MyApp.Remote, options: %{}, effect: :billable, dispatch: :remote, journaled: true}
}
```

```elixir
{Loom.Server,
 instance: MyApp.Loom, workflows: workflows, authenticate: &MyApp.Auth.resolve/1,
 callback_url: "https://loom.example.com",   # how functions reach this server
 push: [
   %{name: "agents", url: "https://agents.example.com/api/loom",
     secret: {:env, "LOOM_PUSH_SECRET"},
     context: %{schema_version: 1, scope: scope, actor: %{id: "push:agents", authority_ref: "push-agents"}},
     operations: [{"agent.research", "1"}],
     timeout_ms: 300_000,          # the platform's function time limit
     max_concurrency: 16}
 ]}
```

- `context` is the worker identity the dispatcher acts as. Give it a dedicated actor
  and grant it the worker actions in your authorization policy.
- `callback_url` must be reachable from the function. Journal calls go there.
- Generate a secret with any Standard Webhooks tool (a `whsec_…` value), or 16+
  random bytes. Set the same value in the function. To rotate, list both secrets
  in Loom and the function, then remove the old one.
- `timeout_ms` should match the platform's limit for the function. Loom stops
  waiting at that point, and the SDK's pause uses it to stop starting new steps.
- Set `throttle: :not_started` only if your platform documents that its 429 or 503
  responses mean the function was never invoked (AWS Lambda's throttling does this).
  Otherwise a throttled invocation counts as a lost one, which is always safe.

## 2. Write the handler

Handlers are the same functions a pull worker runs; see the
[JavaScript](../packages/loom_js/README.md#run-a-worker) and
[Python](../packages/loom_python/README.md#write-a-handler) SDKs. With the
[Vercel AI SDK](../packages/loom_js/README.md#vercel-ai-sdk), wrap the model and tools
so their calls are journaled.

## 3. Serve it on your platform

### Vercel (Next.js)

```js
// app/api/loom/route.js
import { waitUntil } from "@vercel/functions";
import { createPushHandler } from "loom-sdk";
import { research } from "@/agents/research";

export const maxDuration = 300;   // match the endpoint's timeout_ms

export const POST = createPushHandler({
  secret: process.env.LOOM_PUSH_SECRET,
  handlers: { "agent.research": { 1: research } },
  waitUntil,   // optional: answer 202 at once and complete in the background
});
```

### Cloudflare Workers

```js
import { createPushHandler } from "loom-sdk";
import { research } from "./research.js";

export default {
  fetch(request, env, ctx) {
    return createPushHandler({
      secret: env.LOOM_PUSH_SECRET,
      handlers: { "agent.research": { 1: research } },
      waitUntil: (work) => ctx.waitUntil(work),
    })(request);
  },
};
```

### AWS Lambda (function URL)

Node:

```js
import { createPushHandler, toLambdaHandler } from "loom-sdk";
export const handler = toLambdaHandler(createPushHandler({ secret: process.env.LOOM_PUSH_SECRET, handlers }));
```

Python:

```python
from loom_worker import PushHandler
push = PushHandler(os.environ["LOOM_PUSH_SECRET"], {("agent.research", "1"): research})
def handler(event, context):
    return push.lambda_handler(event, context)
```

Set the function's timeout and the endpoint's `timeout_ms` to the same value.

### Cloud Run, containers or any web server

Node:

```js
import { createServer } from "node:http";
import { createPushHandler, toNodeHandler } from "loom-sdk";
createServer(toNodeHandler(createPushHandler({ secret, handlers }))).listen(process.env.PORT);
```

Python (FastAPI shown; any ASGI or WSGI framework works):

```python
from fastapi import FastAPI
from loom_worker import PushHandler

push = PushHandler(os.environ["LOOM_PUSH_SECRET"], {("agent.research", "1"): research})
app = FastAPI()
app.mount("/api/loom", push.asgi)   # Flask/Django: use push.wsgi
```

Mount the handler on the raw request: the signature covers the exact body, so a
JSON body parser must not run first.

## Operating it

- **Attempts** record how the endpoint answered in `remote_worker.push` (endpoint,
  invocation count, HTTP status, latency, result and error) and which dispatcher
  claimed them in `remote_worker.worker_instance`.
- **Worker inventory** lists each endpoint by its actor, with operations,
  concurrency limit and in-flight count. With several server nodes, one node's
  dispatcher holds the row at a time.
- **Metrics:** `Loom.Server.Push.prometheus/1` gives invocations by result,
  in-flight counts and latency per endpoint, for a scrape endpoint you own.
- **Security:** URLs must be HTTPS (loopback HTTP only for tests). Loom refuses
  private and reserved addresses unless `allow_private: true`, pins each connection
  to the address it checked, follows no redirects, and reads at most 128 KiB of a
  response. The function's token reaches only its own attempt's journal, stream,
  status and completion, and expires shortly after the invocation deadline.
