defmodule Loom.Import do
  @moduledoc """
  Offline import of generic standalone Mnesia tables into an empty scoped instance.

  These are trusted host administration functions, not browser or workflow commands.
  Start Mnesia with the original directory/node identity and stop all Loom instances,
  standalone services and database writers before previewing or applying an import.
  Preserve matching host effect receipts, fences and compatible operation code.

  The instance ID and scope must exactly match every source workflow. No identity
  rebinding or product-specific coding conversion is performed. Unsupported records,
  missing tables, nonempty destinations and pending retry schedules reject the import.
  Resolve pending schedules in the original deployment before importing.

  `preview/2` returns counts, a counter floor and a digest without changing records.
  Pass that exact digest to `apply/3`. Apply backs up the database, rechecks the
  source and atomically copies records/counters with a durable import receipt.
  Repeating a successful import returns the original receipt without overwriting
  destination progress. Source tables remain unchanged; never restart their writers.

  After import, start a compatible host. Normal recovery suspends interrupted work;
  the import itself never starts workers. Admission and effect reconciliation remain
  subject to the host's normal authorization. Supported bounds are 10,000 source
  rows and 64 MiB of encoded source row data. Only local Mnesia durability is qualified.
  """

  @spec preview(binary(), map()) :: {:ok, map()} | {:error, atom()}
  def preview(instance_id, scope), do: :loom_import.preview(instance_id, scope)

  @spec apply(binary(), map(), binary()) :: {:ok, map()} | {:error, atom()}
  def apply(instance_id, scope, digest), do: :loom_import.apply(instance_id, scope, digest)
end
