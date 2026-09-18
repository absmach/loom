defmodule Loom.Effects do
  @moduledoc """
  Opt-in durable receipts and cancellation fences for host-owned Mnesia mutations.

  The host starts Mnesia and chooses a dedicated local `disc_copies` table. `open/2`
  creates or verifies it without changing the schema directory or starting Mnesia.
  The table is bounded (default 4096 operations), never evicts receipts, and rejects
  new operations at capacity. The configured limit must match on reopen.

  `accept/2` durably registers the original envelope before work. `complete/3`
  locks that identity and executes a zero-arity callback in the SAME transaction
  as its completed receipt. The callback returns bounded JSON output. Only
  transactional Mnesia writes in the same database belong in it; it may run more
  than once on transaction retry. Never perform network, file, process or dirty
  Mnesia writes there. Exceptions, invalid output and elapsed deadlines roll back
  its transactional writes. Persist an outbox row in that callback if needed;
  delivery, remote idempotency and remote fencing remain host-owned.

  Cancellation takes the same lock. Whichever terminal outcome commits first wins;
  subsequent completion/cancellation returns that exact receipt without a callback.
  This fences mutations made through this helper only, not an external process.
  `cancel/2` requires an existing record. `fence/2` also creates a durable cancelled
  tombstone before acceptance, preventing a delayed delivery from starting work.
  New fences consume capacity and remain possible after the operation deadline;
  capacity exhaustion or any other error never proves cancellation.
  Missing evidence returns an error and never proves cancellation. Changed generation,
  attempt, input or operation settings under the same scoped operation ID conflict.

  Results use the normal operation-result schema. Host authorization must verify
  the full result against `inspect/2`; a receipt string alone grants no authority.
  These functions accept trusted host envelopes, not browser-supplied identities.
  They do not grant native action permissions or resume a workflow.

  Successful calls synchronize the local Mnesia log before returning. Nested
  transactions are rejected. Keep receipts/fences for as long as an old execution
  can reappear; deleting them or restoring an old backup can allow duplicate effects.
  Cluster failover, power-loss guarantees and storage-loss repair are not qualified.
  """
  @type handle :: {:loom_effects_mnesia, atom()}
  @type result :: {:ok, map()} | {:error, atom()}

  @spec open(atom(), pos_integer()) :: {:ok, handle()} | {:error, atom()}
  def open(table, limit \\ 4096), do: :loom_effects_mnesia.open(table, limit)

  @spec accept(handle(), map()) :: result()
  def accept(handle, envelope), do: :loom_effects_mnesia.accept(handle, envelope)

  @spec complete(handle(), map(), (-> term())) :: result()
  def complete(handle, envelope, transaction),
    do: :loom_effects_mnesia.complete(handle, envelope, transaction)

  @spec cancel(handle(), map()) :: result()
  def cancel(handle, envelope), do: :loom_effects_mnesia.cancel(handle, envelope)

  @doc "Persist a cancellation fence even before acceptance; completed work keeps its receipt."
  @spec fence(handle(), map()) :: result()
  def fence(handle, envelope), do: :loom_effects_mnesia.fence(handle, envelope)

  @spec inspect(handle(), map()) :: result()
  def inspect(handle, envelope), do: :loom_effects_mnesia.inspect(handle, envelope)
end
