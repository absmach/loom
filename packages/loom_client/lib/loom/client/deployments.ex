# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Client.Deployments do
  @moduledoc """
  Workflow versions deployed to a running server (`Loom.Server.Deployments`). Reading
  needs an application credential, `deploy/2` and `retire/2` an operator's. Both are
  safe to repeat.
  """
  alias Loom.Client.Transport

  @doc "The active versions, those retired last, the operations, and what became of the server's folder."
  def list(client), do: Transport.request(client, :get, "/v1/deployments")

  @doc "One version with its definition, also when it was retired."
  def get(client, name, version) do
    path =
      Enum.map_join([name, version], "/", &URI.encode(&1, fn c -> URI.char_unreserved?(c) end))

    Transport.request(client, :get, "/v1/deployments/" <> path)
  end

  @doc """
  Deploy `"workflows"` (definitions), and optionally `"operations"` (settings by
  `name@version`) and `"dry_run"`. All or nothing: a refusal lists every problem.
  """
  def deploy(client, command), do: Transport.request(client, :post, "/v1/deployments", command)

  @doc """
  Retire `"workflows"` (`[name, version]` pairs) that were deployed over the API;
  `"operations"` also removes operations no active version names.
  """
  def retire(client, command),
    do: Transport.request(client, :post, "/v1/deployments/retire", command)
end
