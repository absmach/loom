# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Client.Retention do
  @moduledoc """
  One bounded retention sweep over the public lifecycle API.

  Persist the returned cursor in a normal workflow checkpoint or scheduled-job
  receipt. A nil cursor completes a scan; begin the next scan with an empty cursor.
  At most eight workflows are inspected per call. Archive/prune identities bind
  the workflow revision, so restarting a sweep reuses the same commands.
  """
  alias Loom.Client.Lifecycle

  def sweep(client, after_id \\ "") do
    with {:ok, page} <-
           Lifecycle.retention_candidates(client, %{"after_id" => after_id, "limit" => 8}) do
      outcomes =
        Enum.map(page["candidates"], fn row ->
          id = row["workflow_id"]
          revision = row["revision"]
          key = Base.encode16(:crypto.hash(:sha256, "#{id}:#{revision}"), case: :lower)

          prepare = %{
            "workflow_id" => id,
            "expected_revision" => revision,
            "command_id" => "archive-#{key}"
          }

          result =
            with {:ok, manifest} <- Lifecycle.archive_prepare(client, prepare) do
              Lifecycle.archive_prune(
                client,
                Map.merge(prepare, %{
                  "command_id" => "prune-#{key}",
                  "manifest_digest" => manifest["manifest_digest"]
                })
              )
            end

          %{workflow_id: id, result: result}
        end)

      {:ok, %{next_after: page["next_after"], outcomes: outcomes}}
    end
  end
end
