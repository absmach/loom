# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule EmbeddedHost.Application do
  use Application

  @impl true
  def start(_type, _args) do
    entry = %{module: EmbeddedHost.Operation, options: %{}, effect: :read_only}

    common = [
      authorization: %{module: EmbeddedHost.Policy, options: %{}},
      operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}
    ]

    Supervisor.start_link(
      [
        EmbeddedHost.Storage,
        EmbeddedHost.Storage.instance(
          Keyword.merge(common, id: "example-a", name: EmbeddedHost.A)
        ),
        EmbeddedHost.Storage.instance(
          Keyword.merge(common, id: "example-b", name: EmbeddedHost.B)
        )
      ],
      strategy: :one_for_one,
      auto_shutdown: if(EmbeddedHost.Storage.postgres?(), do: :any_significant, else: :never),
      name: EmbeddedHost.Supervisor
    )
  end
end
