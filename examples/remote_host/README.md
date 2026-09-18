# Authenticated remote host example

This example connects a durable `Loom.Outbox` sender to a separate Mnesia receiver
through the public SDK's `submit/2`, `inspect/2` and `cancel/3` callbacks. The receiver
uses `Loom.Effects` to commit a draft and receipt together. No model, paid service,
Phoenix endpoint or dashboard server is needed.

Run the complete isolated qualification from the repository root:

```sh
python3 scripts/check_remote_host.py
```

It creates temporary sender/receiver databases and a private random key file, boots
five sender VMs and two receiver VMs, and removes them afterward. The receiver binds
an ephemeral **loopback-only** port. Tests require local socket permission.

For the host integration tests:

```sh
cd examples/remote_host
mix deps.get
mix test
mix format --check-formatted mix.exs 'lib/**/*.ex' 'test/**/*.exs' 'scripts/*.exs'
```

## What happens

1. `RemoteHost.Operation.submit/2` persists the original envelope and pinned receiver
   identity in the sender outbox. It returns `uncertain`, because local queue admission
   is not a remote receipt. Loom suspends the workflow with its reservation intact.
2. `RemoteHost.Sender` dispatches at most four due entries per supervised batch.
   Current sender authority is checked before transport and after verification.
   The receiver independently checks its allowed instance, scope, operation/version,
   effect class and current action permission.
3. The receiver returns a correlated, authenticated receipt. The sender verifies it
   with an authenticated inspection before settling its local outbox row.
4. Explicit `Loom.reconcile/3` performs a read-only receiver inspection. It never
   calls dispatch, even if the original delivery has not arrived. Native completion
   policy checks fresh receiver evidence. Completion releases capacity and records
   verified usage while leaving the workflow suspended.
5. Explicit `Loom.cancel_effect/3` persists outbox fence intent and dispatches it.
   A fence before delivery prevents the mutation. If completion already won, the
   adapter reports that completed receipt. A request or timeout never proves cleanup.
6. Explicit `Loom.resume/3` completes a workflow whose final step was reconciled,
   without creating another attempt. That path has an ETS/Mnesia engine regression.

## Identity and authentication

The receiver generates an incarnation ID once and persists it beside its effect
ledger. A trusted host configuration pins that ID; the sender also persists it as
the outbox destination. A changed receiver configuration cannot repoint an old
operation. Receiver restart preserves the ID. A replacement/fresh ledger gets a
new ID and requires a separate host migration/reconciliation procedure.

The example uses a 32-byte shared key and HMAC-SHA256 over bounded uncompressed
Erlang external terms. It authenticates before safe decoding, rejects compressed
terms, and binds replies to receiver identity, action, a fresh request nonce and the
exact request digest. Wrong keys, modified frames and responses from another request
are rejected. Frames are capped at 128 KiB; connect/read/write timeouts are one second.
There are at most sixteen receiver connection handlers plus its acceptor.

The shared key belongs only in trusted runtime configuration. It is never serialized
into operation envelopes, outbox rows, remote references or endpoint metadata. The
qualification script generates it in a private temporary directory with mode 0600.
Receiver endpoint metadata is written atomically after identity persistence.

This loopback protocol authenticates messages; it **does not encrypt them**. It is
an executable qualification example, not an Internet service or a general production
transport. A production host must supply its own deployment security, identity and
key lifecycle. The fixture grant backend (`RemoteHost.set_permission/3`) is process
configuration for testing current authority, not an identity provider. Both peers
trust holders of the shared key. Receiver mutation deduplication, rather than a nonce
cache, makes repeated authenticated delivery safe at this specific effect boundary.

## Failure qualification and limits

The seven-VM scenario queues two workflows, loses a completion reply after receiver
commit, persists cancellation through the public SDK, abruptly stops the receiver,
and restarts it with the same identity. The supervised sender redelivers the original
operation, obtaining the one saved mutation. SDK reconciliation recovers its remote
reference and settles capacity/usage with one attempt. Another sender restart verifies
those receipts and explicit continuation. Sender attempts remain two for the lost
reply and zero deliveries/one fence for the cancelled operation.

The nine integration tests also cover read-only inspection before delivery, wrong
keys/pins, malformed/compressed/oversized frames, stale signed responses, forged
receipts, scope denial, revoked sender/receiver/native authority, and both terminal
cancellation orderings. The draft mutation has verified **zero** usage; no provider
is invoked. Inspection is required to verify cancellation evidence, so hosts must
grant the appropriate bounded cleanup/read authority.

The example uses local single-node Mnesia per peer. Restoring stale databases,
cluster failover, power-loss guarantees, encrypted transport and arbitrary external
executor cleanup remain outside this qualification. Enqueue is not atomic with an
unrelated business transaction. Polling never resets outbox limits or automatically
resumes a Loom workflow. See the [outbox contract](../../docs/internal/design/durable-outbox.md)
and [receiver boundary](../../docs/internal/design/remote-effect-boundary.md).

## Read-only receiver health

`Loom.executors(RemoteHost.Loom, RemoteHost.context())` now invokes the host's
`Loom.ExecutorInventory` provider. Its `health` request reuses authenticated frames,
the receiver pin, nonce and exact request digest. Sender and receiver independently
check current `:health` permission; native `:observe_executors` and per-row
`:observe_executor` also apply. The receiver only accepts its exact instance/scope.

Healthy means the authenticated receiver processed the health request with Mnesia
running. It does not establish progress of a job, downstream health or free slots;
activity/concurrency remain unknown. Health reads never deliver outbox work or
inspect/mutate effect receipts. Receiver loss yields unavailable data. The example
probes on demand under the native callback deadline; production providers should
serve cached observations and own probe rate limits. The loopback/no-encryption
boundary still applies. Integration tests cover wrong keys/pins, authority and
receiver loss; every sender boot in the multi-VM fixture observes the pinned receiver
across its restart. See the [inventory contract](../../docs/internal/design/executor-inventory.md).
