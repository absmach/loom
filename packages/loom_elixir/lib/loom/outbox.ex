defmodule Loom.Outbox do
  @moduledoc """
  Opt-in durable sender dispatch for a qualified deduplicating, fencing receiver.

  PostgreSQL hosts use `open({:postgres, pool, namespace}, options)` with a
  migrated runtime pool and a stable binary namespace (1–256 bytes). Claims,
  counters, cancellation intent and receipts persist in PostgreSQL. Callbacks run
  after the claim commits, outside database transactions. Claim tokens/epochs
  stay private; stale or expired claim acknowledgements cannot settle a row.
  `pending/2` uses an indexed, bounded due query. There is no automatic retry
  of uncertain commits: inspect first. The receiver may own a separate database.

  During the staged migration, the legacy host starts Mnesia, chooses a dedicated
  local disc table, authenticates the
  receiver and supervises calls to `dispatch/3`. This helper starts no polling loop
  and changes no workflow state. Only original `:idempotent_mutation` envelopes
  up to 64 KiB are supported. The receiver must deduplicate the exact identity and
  fence transactional effects, as `Loom.Effects` does; a label alone is insufficient.

  `enqueue/3` durably binds the full envelope and a host-owned destination alias.
  Aliases are not credentials or browser-selected URLs. `request_cancel/2` persists
  fence intent and invalidates an in-flight acknowledgement; it does not prove
  cancellation. `inspect/2` returns the local sender snapshot, not live remote state.
  Snapshots contain private envelopes/evidence and are for trusted host use only.

  `dispatch/3` durably claims one attempt, then invokes callbacks outside database
  transactions. Supply a map with exactly these functions:

    * `:authorize` — `(action, destination, envelope) -> :ok | other`, checked
      immediately before transport and again after receipt verification.
    * `:deliver` — `(action, destination, envelope) -> {:ok, receiver_result} | other`.
    * `:verify` — `(action, destination, envelope, result) -> true | other`, verifying
      actual receiver evidence, not merely a receipt string or matching schema.

  Actions are `:deliver`, `:inspect` and `:fence`. Known running work and expired
  deliveries use inspection; cancellation uses fencing even after the deadline.
  Current cleanup authority may differ from authority to execute. Receiver-side
  authorization is also mandatory. The host supplies all callbacks from trusted code.

  Correlated verified completed/cancelled receipts settle once; running receipts,
  lost evidence, denials, exceptions and timeouts retain uncertainty. Local callback
  termination never proves remote cleanup. Cancellation can race a transmitted
  delivery; the receiver's atomic fence/receipt decides the actual outcome.

  Options are persisted and must match on reopen: `:limit` (default/max 4096),
  `:max_attempts` (default 8, max 32 per delivery/inspection or fence series),
  `:retry_delay_ms` (default 1000, 0–60000) and `:timeout_ms` (default/max 5000).
  The callback timeout covers all three callbacks. A durable claim expires after
  timeout + 1000 ms; a killed dispatcher leaves it uncertain until then. System
  clocks must be trustworthy. Receiver deduplication remains mandatory across expiry.
  Snapshots expose `:claim_expires_unix_ms` (0 without a claim); claim tokens stay
  private. Attempt counts include denied, failed and interrupted dispatch claims.

  On Mnesia, `pending/2` scans the bounded table and returns at most 100 due snapshots. Exhausted
  entries stay inspectable; cancellation has its own bounded attempt allowance.
  No receipts are pruned and restart never replenishes limits. Nested transactions
  are rejected; enqueue is not atomic with a separate host mutation. Successful
  writes synchronize the local Mnesia log. A durability error can follow a commit:
  inspect before retrying. Storage loss, stale backup restore, production transport,
  cluster failover and arbitrary external side effects are outside this contract.
  """
  @type handle :: {:loom_outbox_mnesia, atom()} | {:loom_outbox_pg, map(), binary()}
  @type result :: {:ok, map()} | {:error, atom()}

  @spec open(atom() | {:postgres, map(), binary()}, map()) :: {:ok, handle()} | {:error, atom()}
  def open(storage, options \\ %{})

  def open({:postgres, pool, namespace}, options),
    do: :loom_outbox_pg.open(pool, namespace, options)

  def open(table, options), do: :loom_outbox_mnesia.open(table, options)

  @spec enqueue(handle(), map(), binary()) :: result()
  def enqueue({:loom_outbox_pg, _, _} = handle, envelope, destination),
    do: :loom_outbox_pg.enqueue(handle, envelope, destination)

  def enqueue(handle, envelope, destination),
    do: :loom_outbox_mnesia.enqueue(handle, envelope, destination)

  @spec request_cancel(handle(), map()) :: result()
  def request_cancel({:loom_outbox_pg, _, _} = handle, envelope),
    do: :loom_outbox_pg.request_cancel(handle, envelope)

  def request_cancel(handle, envelope), do: :loom_outbox_mnesia.request_cancel(handle, envelope)

  @spec inspect(handle(), map()) :: result()
  def inspect({:loom_outbox_pg, _, _} = handle, envelope),
    do: :loom_outbox_pg.inspect(handle, envelope)

  def inspect(handle, envelope), do: :loom_outbox_mnesia.inspect(handle, envelope)

  @spec pending(handle(), 1..100) :: {:ok, [map()]} | {:error, atom()}
  def pending(handle, limit \\ 100)
  def pending({:loom_outbox_pg, _, _} = handle, limit), do: :loom_outbox_pg.pending(handle, limit)
  def pending(handle, limit), do: :loom_outbox_mnesia.pending(handle, limit)

  @spec dispatch(handle(), map(), map()) :: result()
  def dispatch({:loom_outbox_pg, _, _} = handle, envelope, callbacks),
    do: :loom_outbox_pg.dispatch(handle, envelope, callbacks)

  def dispatch(handle, envelope, callbacks),
    do: :loom_outbox_mnesia.dispatch(handle, envelope, callbacks)
end
