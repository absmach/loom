# Inbound webhooks

Loom can receive webhooks from Stripe, GitHub, Slack and any service that signs its
requests. It checks the signature, then publishes the request body as an
[event](concepts.md). Everything that works on events then works on webhooks:

- event triggers start runs, with payload filters and batching;
- steps wait for a matching event in code (`waitForEvent`);
- definitions cancel runs on a matching event (`cancel_on`).

There is no glue service to run and no bearer token to give the provider.

## Configure sources

Sources are part of the `Loom.Server` configuration, with secrets taken from the
environment:

```elixir
{Loom.Server,
 instance: MyApp.Loom,
 workflows: workflows,
 authenticate: &MyApp.Auth.resolve/1,
 webhooks: [
   %{name: "stripe", verify: :stripe, secret: {:env, "STRIPE_WEBHOOK_SECRET"},
     context: webhook_context},
   %{name: "github", verify: :github, secret: {:env, "GITHUB_WEBHOOK_SECRET"},
     context: webhook_context},
   %{name: "slack", verify: :slack, secret: {:env, "SLACK_SIGNING_SECRET"},
     context: webhook_context},
   %{name: "shop", verify: {:hmac_sha256, header: "x-shopify-hmac-sha256", encoding: :base64},
     secret: {:env, "SHOPIFY_SECRET"}, context: webhook_context, type: "shop.order"}
 ]}
```

Point the provider at `https://loom.example.com/v1/webhooks/<name>`.

`context` is the trusted context the events are published with. Give it a dedicated
actor with `publish_event` authority in the scope of the event triggers. A `secret`
can be a list while you rotate it; any listed secret verifies.

| `verify` | Checks | Event type | Event ID |
| --- | --- | --- | --- |
| `:stripe` | `Stripe-Signature` (`t=…,v1=…`) over `t.body` | `stripe.<type>`, such as `stripe.checkout.session.completed` | the event's `id` |
| `:github` | `X-Hub-Signature-256` over the body | `github.<X-GitHub-Event>`, such as `github.pull_request` | `X-GitHub-Delivery` |
| `:slack` | `X-Slack-Signature` over `v0:timestamp:body` | `slack.<type>`: the Events API event's type, an interaction's type, or `slack.command` | `event_id` |
| `:standard_webhooks` | `webhook-signature` over `id.timestamp.body` ([Standard Webhooks](https://www.standardwebhooks.com/), used by Svix-based providers); `whsec_` secret | `<name>.<type>` | `webhook-id` |
| `{:hmac_sha256, header:, encoding: :hex \| :base64, prefix:, id_header:}` | an HMAC-SHA256 of the body in one header | `<name>.<type>`, or `<name>` | the `id_header` value |

Set `type:` on a source to give all its events one fixed type. Event IDs are
prefixed with the source name (`stripe:evt_…`). Event triggers deduplicate by event
ID, so a provider's redelivery does not start a second run. A source without a
delivery ID uses a hash of the body.

Signatures that carry a timestamp (Stripe, Slack, Standard Webhooks) must be within
`tolerance_s` of now (default 300 seconds). This stops an old request from being
replayed. Loom answers Slack's `url_verification` challenge itself.

## Use the events

```elixir
Loom.EventTrigger.create(fulfil, "fulfil-paid", "create-fulfil-paid",
  "stripe.checkout.session.completed",
  filter: [Loom.EventTrigger.filter(["data", "object", "payment_status"], "paid")],
  reason: "fulfil paid checkouts")
```

The payload is the provider's JSON body; a body that is not an object becomes
`{"data": …}`. Form-encoded bodies, such as Slack slash commands and interactions,
become string fields, and a `payload` field that holds JSON is decoded, so filters
can reach inside Slack interactions. A run started by a trigger receives
`{"event": {"id", "type", "payload"}, "trigger_id", "params"}`.

## Responses and limits

| Status | When |
| --- | --- |
| 200 | Published, or a redelivery of an event already published: `{received, event_id, type}` |
| 401 | Missing or wrong signature (`webhook_signature_invalid`), or a timestamp outside the tolerance (`webhook_timestamp_expired`) |
| 404 | No source with that name |
| 413 | Body over `max_bytes` (default 256 KiB, at most 1 MiB) |
| 422 | The decoded payload is over the 64 KiB event limit (`payload_limit_exceeded`), the body is not valid JSON, or the derived type is not a valid ID |

Other errors are reported as `POST /v1/events` reports them, for example 403 when the
source's context lacks `publish_event`. Providers retry deliveries that do not
return 2xx. Triggers start nothing new for a retried event ID, but a step that began
waiting for the event type after the first delivery can still match the retry.

Webhook payloads are readable by Loom, because triggers and waits filter on them;
[payload encryption](payload-encryption.md) does not apply to events.
