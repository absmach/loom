defmodule Loom.Effects do
  @moduledoc """
  Opt-in durable receipts and cancellation fences for host-owned mutations.

  PostgreSQL: use `open({:postgres, pool, namespace}, limit)` with a migrated
  `Loom.Postgres` pool and a stable binary namespace (1–256 bytes). The database
  may be separate from the workflow database. No workflow owner is required.
  `complete/3` takes a ONE-arity callback: `fn tx -> ... end`. Execute host SQL
  with `query(tx, sql, params)` so the business write and receipt commit together.
  The context works only in that callback process and expires on return. Only
  SELECT/INSERT/UPDATE/DELETE/WITH statements are accepted; never manage the
  transaction or session yourself. SQL and called functions must be trusted.
  Schema/role setup is explicit; this API never creates host business tables.

  Remote receivers use `open_receiver/2` instead of `open/2` and read their ID
  with `receiver_identity/1`. Every operation verifies the handle's pinned ID
  under the receipt lock. A changed or missing identity fails closed; a populated
  ledger without identity requires explicit offline migration, not a new random ID.
  Plain local handles cannot access a namespace that has a receiver identity.
  Identity is not authentication: signing keys and current authority remain host-owned.

  PostgreSQL callbacks run once per completion call, without automatic retry.
  Query errors poison the transaction even if rescued. `:durability_unknown`
  means inspect the receipt before deciding what to do; it does not prove rollback.
  Namespace locking serializes admission and settlement, including cancellation.
  Nested host/workflow SQL transactions are rejected. This API does not provide
  atomic enqueue with an arbitrary application transaction.

  The following Mnesia API remains during the planned migration:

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
  @type handle ::
          {:loom_effects_mnesia, atom()}
          | {:loom_effects_pg, map(), binary()}
          | {:loom_effects_pg, map(), binary(), binary()}
  @opaque transaction :: {:loom_pg_host_tx, reference()}
  @type result :: {:ok, map()} | {:error, atom()}

  @spec open(atom() | {:postgres, map(), binary()}, pos_integer()) ::
          {:ok, handle()} | {:error, atom()}
  def open(storage, limit \\ 4096)
  def open({:postgres, pool, namespace}, limit), do: :loom_effects_pg.open(pool, namespace, limit)
  def open(table, limit), do: :loom_effects_mnesia.open(table, limit)

  @doc "Open a PostgreSQL receipt namespace pinned to a durable receiver identity."
  @spec open_receiver({:postgres, map(), binary()}, pos_integer()) ::
          {:ok, handle()} | {:error, atom()}
  def open_receiver(storage, limit \\ 4096)

  def open_receiver({:postgres, pool, namespace}, limit),
    do: :loom_effects_pg.open_receiver(pool, namespace, limit)

  def open_receiver(_, _), do: {:error, :invalid_options}

  @doc "Read and verify the receiver identity pinned by open_receiver/2."
  @spec receiver_identity(handle()) :: {:ok, binary()} | {:error, atom()}
  def receiver_identity(handle), do: :loom_effects_pg.receiver_identity(handle)

  @spec accept(handle(), map()) :: result()
  def accept({:loom_effects_pg, _, _, _} = handle, envelope),
    do: :loom_effects_pg.accept(handle, envelope)

  def accept({:loom_effects_pg, _, _} = handle, envelope),
    do: :loom_effects_pg.accept(handle, envelope)

  def accept(handle, envelope), do: :loom_effects_mnesia.accept(handle, envelope)

  @spec complete(handle(), map(), (-> term()) | (transaction() -> term())) :: result()
  def complete({:loom_effects_pg, _, _, _} = handle, envelope, transaction),
    do: :loom_effects_pg.complete(handle, envelope, transaction)

  def complete({:loom_effects_pg, _, _} = handle, envelope, transaction),
    do: :loom_effects_pg.complete(handle, envelope, transaction)

  def complete(handle, envelope, transaction),
    do: :loom_effects_mnesia.complete(handle, envelope, transaction)

  @spec cancel(handle(), map()) :: result()
  def cancel({:loom_effects_pg, _, _, _} = handle, envelope),
    do: :loom_effects_pg.cancel(handle, envelope)

  def cancel({:loom_effects_pg, _, _} = handle, envelope),
    do: :loom_effects_pg.cancel(handle, envelope)

  def cancel(handle, envelope), do: :loom_effects_mnesia.cancel(handle, envelope)

  @doc "Persist a cancellation fence even before acceptance; completed work keeps its receipt."
  @spec fence(handle(), map()) :: result()
  def fence({:loom_effects_pg, _, _, _} = handle, envelope),
    do: :loom_effects_pg.fence(handle, envelope)

  def fence({:loom_effects_pg, _, _} = handle, envelope),
    do: :loom_effects_pg.fence(handle, envelope)

  def fence(handle, envelope), do: :loom_effects_mnesia.fence(handle, envelope)

  @spec inspect(handle(), map()) :: result()
  def inspect({:loom_effects_pg, _, _, _} = handle, envelope),
    do: :loom_effects_pg.inspect(handle, envelope)

  def inspect({:loom_effects_pg, _, _} = handle, envelope),
    do: :loom_effects_pg.inspect(handle, envelope)

  def inspect(handle, envelope), do: :loom_effects_mnesia.inspect(handle, envelope)

  @doc "Execute parameterized host SQL on the completion callback's PostgreSQL connection. Errors abort completion."
  @spec query(transaction(), iodata(), list()) :: tuple()
  def query(transaction, sql, params \\ []), do: :loom_effects_pg.query(transaction, sql, params)
end
