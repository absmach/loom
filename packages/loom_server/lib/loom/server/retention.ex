# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.Retention do
  @moduledoc """
  Deletes finished runs older than `days`, in the background (`LOOM_RETENTION_DAYS`).

  At start it sets the lifecycle policy's `min_age_ms` to `days`. Then, every
  `interval_ms` (default 5 minutes) and for as long as each round finds work:

    * with an archive configured, it archives and prunes the runs old enough
      (`archive_prepare`, `archive_prune`), so each run is archived before it goes;
    * it deletes the runs old enough (`retention_expire`), children before their
      parents, eight at a time.

  A deleted run reads as not found, and a repeated submission starts it again; its
  charges stay counted in the accounting history. Runs still open in any way (a held
  reservation, an unsettled provider call) wait for a later round. Failures are
  logged and retried next round.
  """
  use GenServer
  require Logger

  @day 86_400_000

  def start_link(options), do: GenServer.start_link(__MODULE__, options)

  @impl true
  def init(options) do
    state = %{
      instance: Keyword.fetch!(options, :instance),
      context: Keyword.fetch!(options, :context),
      age: Keyword.get_lazy(options, :age_ms, fn -> Keyword.fetch!(options, :days) * @day end),
      interval: Keyword.get(options, :interval_ms, 300_000),
      archive: Keyword.get(options, :archive, false),
      archived: "",
      expired: ""
    }

    {:ok, state, {:continue, :policy}}
  end

  @impl true
  def handle_continue(:policy, state) do
    case policy(state) do
      :ok -> :ok
      {:error, reason} -> Logger.error("Retention could not set its age: #{inspect(reason)}")
    end

    send(self(), :round)
    {:noreply, state}
  end

  @impl true
  def handle_info(:round, state) do
    {busy, state} = sweep(state)
    Process.send_after(self(), :round, if(busy, do: 200, else: state.interval))
    {:noreply, state}
  end

  def handle_info(_, state), do: {:noreply, state}

  # The policy's age, set once; another revision may have moved it since.
  defp policy(%{instance: i, context: c, age: age}) do
    with {:ok, current} <- Loom.Lifecycle.policy_get(i, c, %{}) do
      if current.min_age_ms == age do
        :ok
      else
        command =
          current
          |> Map.take([
            :min_age_ms,
            :max_workflows,
            :max_hot_workflows,
            :max_history_rows,
            :max_lifecycle_rows
          ])
          |> Map.merge(%{
            min_age_ms: age,
            expected_revision: current.revision,
            command_id: "loom-server-retention-#{age}-#{current.revision}"
          })

        with {:ok, _} <- Loom.Lifecycle.policy_set(i, c, command), do: :ok
      end
    end
  end

  # One page of archiving (when configured) and one of deleting; busy while either
  # did something or has more to scan.
  defp sweep(state) do
    {archived, state} = if state.archive, do: archive(state), else: {false, state}
    {expired, state} = expire(state)
    {archived or expired, state}
  end

  defp archive(%{instance: i, context: c} = state) do
    case Loom.Lifecycle.retention_candidates(i, c, %{after_id: state.archived, limit: 32}) do
      {:ok, page} ->
        Enum.each(page.candidates, fn %{workflow_id: id, revision: revision} ->
          key = Base.encode16(:crypto.hash(:sha256, "#{id}:#{revision}"), case: :lower)
          prepare = %{workflow_id: id, expected_revision: revision, command_id: "archive-" <> key}

          with {:ok, manifest} <- Loom.Lifecycle.archive_prepare(i, c, prepare),
               {:ok, _} <-
                 Loom.Lifecycle.archive_prune(
                   i,
                   c,
                   Map.merge(prepare, %{
                     command_id: "prune-" <> key,
                     manifest_digest: manifest.manifest_digest
                   })
                 ) do
            :ok
          else
            {:error, reason} ->
              Logger.warning("Retention could not archive #{id}: #{inspect(reason)}")
          end
        end)

        next = cursor(page.next_after)
        {next != "", %{state | archived: next}}

      {:error, reason} ->
        Logger.warning("Retention could not list runs to archive: #{inspect(reason)}")
        {false, state}
    end
  end

  defp expire(%{instance: i, context: c} = state) do
    case Loom.Lifecycle.retention_expire(i, c, %{after_id: state.expired, limit: 8}) do
      {:ok, %{workflow_ids: ids, next_after: next}} ->
        if ids != [], do: Logger.info("Retention deleted #{length(ids)} finished runs")
        next = cursor(next)
        {ids != [] or next != "", %{state | expired: next}}

      {:error, reason} ->
        Logger.warning("Retention could not delete runs: #{inspect(reason)}")
        {false, state}
    end
  end

  defp cursor(next) when is_binary(next), do: next
  defp cursor(_), do: ""
end
