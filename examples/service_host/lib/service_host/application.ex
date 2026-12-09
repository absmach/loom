# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule ServiceHost.Application do
  @moduledoc "A releasable deterministic service fixture; replace Fixture with your trusted registry and policy."
  use Application
  @impl true
  def start(_, _) do
    # Keep secret callbacks out of runtime.exs release configuration serialization.
    config =
      Application.fetch_env!(:service_host, :postgres)
      |> Map.put(:password, fn -> System.fetch_env!("LOOM_PG_PASSWORD") end)

    authenticate =
      case System.get_env("LOOM_CREDENTIAL_FILE") do
        nil ->
          legacy_credentials()

        file ->
          {:ok, _} = Loom.Server.Credentials.inspect_file(file)
          Loom.Server.Credentials.resolver(file)
      end

    ServiceHost.TraceFixture.start()

    supervisor =
      if Application.fetch_env!(:service_host, :ha), do: Loom.Server.HA, else: Loom.Server.Host

    supervisor.start_link(
      pool_name: :service_host_pool,
      postgres: config,
      instance: [
        id: Application.fetch_env!(:service_host, :instance_id),
        name: ServiceHost.Instance,
        budget_microunits: 100_000,
        tracing: System.get_env("LOOM_TRACE_FILE") != nil,
        operations: ServiceHost.Fixture.operations(),
        remote: %{
          recovery: Application.fetch_env!(:service_host, :remote_recovery),
          max_outstanding: 64,
          cancel_grace_ms: 8000
        },
        authorization: %{module: ServiceHost.Fixture, options: %{}}
      ],
      server: [
        http: [ip: {127, 0, 0, 1}, port: Application.fetch_env!(:service_host, :http_port)],
        workflows: ServiceHost.Fixture.workflows(),
        authenticate: authenticate
      ]
    )
  end

  defp legacy_credentials do
    app_token = System.fetch_env!("LOOM_APP_TOKEN")
    worker_token = System.fetch_env!("LOOM_WORKER_TOKEN")

    true =
      byte_size(app_token) >= 24 and byte_size(worker_token) >= 24 and app_token != worker_token

    fn token ->
      cond do
        Plug.Crypto.secure_compare(token, app_token) ->
          ServiceHost.Fixture.principal(:application)

        Plug.Crypto.secure_compare(token, worker_token) ->
          ServiceHost.Fixture.principal(:worker)

        true ->
          :error
      end
    end
  end
end
