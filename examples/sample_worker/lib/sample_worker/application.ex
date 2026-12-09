# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule SampleWorker.Application do
  @moduledoc "Independent deterministic worker: no engine, model or product dependencies."
  use Application
  @impl true
  def start(_, _) do
    false = Code.ensure_loaded?(:loom_control)
    false = Code.ensure_loaded?(:loom_store)
    directory = System.get_env("LOOM_WORKER_STATE", "/state")
    effects = Path.join(directory, "effects")
    File.mkdir_p!(effects)

    client = %{
      url: System.fetch_env!("LOOM_SERVICE_URL"),
      token: fn ->
        System.fetch_env!("LOOM_WORKER_TOKEN_FILE") |> File.read!() |> String.trim()
      end
    }

    Supervisor.start_link(
      [
        {Loom.Client.Worker.Runtime,
         [
           name: SampleWorker.Runtime,
           client: client,
           directory: Path.join(directory, "journal"),
           concurrency: 2,
           operations:
             Map.new(
               ["sample.draft", "sample.review"] ++
                 Enum.map(Map.keys(AuthoringWorker.Contracts.all()), &elem(&1, 0)),
               &{{&1, "1"}, {SampleWorker.Operation, %{directory: effects}}}
             )
         ]}
      ],
      strategy: :one_for_one,
      name: SampleWorker.Supervisor
    )
  end
end
