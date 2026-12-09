# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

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

  Keep receipts and fences for as long as an old execution can reappear. Restoring
  a stale backup requires reconciliation before execution resumes.
  """
  @type handle ::
          {:loom_effects_pg, map(), binary()}
          | {:loom_effects_pg, map(), binary(), binary()}
  @opaque transaction :: {:loom_pg_host_tx, reference()}
  @type result :: {:ok, map()} | {:error, atom()}

  @spec open({:postgres, map(), binary()}, pos_integer()) ::
          {:ok, handle()} | {:error, atom()}
  def open(storage, limit \\ 4096)
  def open({:postgres, pool, namespace}, limit), do: :loom_effects_pg.open(pool, namespace, limit)
  def open(_, _), do: {:error, :invalid_options}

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

  def accept(_, _), do: {:error, :invalid_options}

  @spec complete(handle(), map(), (transaction() -> term())) :: result()
  def complete({:loom_effects_pg, _, _, _} = handle, envelope, transaction),
    do: :loom_effects_pg.complete(handle, envelope, transaction)

  def complete({:loom_effects_pg, _, _} = handle, envelope, transaction),
    do: :loom_effects_pg.complete(handle, envelope, transaction)

  def complete(_, _, _), do: {:error, :invalid_options}

  @spec cancel(handle(), map()) :: result()
  def cancel({:loom_effects_pg, _, _, _} = handle, envelope),
    do: :loom_effects_pg.cancel(handle, envelope)

  def cancel({:loom_effects_pg, _, _} = handle, envelope),
    do: :loom_effects_pg.cancel(handle, envelope)

  def cancel(_, _), do: {:error, :invalid_options}

  @doc "Persist a cancellation fence even before acceptance; completed work keeps its receipt."
  @spec fence(handle(), map()) :: result()
  def fence({:loom_effects_pg, _, _, _} = handle, envelope),
    do: :loom_effects_pg.fence(handle, envelope)

  def fence({:loom_effects_pg, _, _} = handle, envelope),
    do: :loom_effects_pg.fence(handle, envelope)

  def fence(_, _), do: {:error, :invalid_options}

  @spec inspect(handle(), map()) :: result()
  def inspect({:loom_effects_pg, _, _, _} = handle, envelope),
    do: :loom_effects_pg.inspect(handle, envelope)

  def inspect({:loom_effects_pg, _, _} = handle, envelope),
    do: :loom_effects_pg.inspect(handle, envelope)

  def inspect(_, _), do: {:error, :invalid_options}

  @doc "Execute parameterized host SQL on the completion callback's PostgreSQL connection. Errors abort completion."
  @spec query(transaction(), iodata(), list()) :: tuple()
  def query(transaction, sql, params \\ []), do: :loom_effects_pg.query(transaction, sql, params)
end
