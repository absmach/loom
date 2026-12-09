# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.TelemetryTest do
  use ExUnit.Case, async: true

  defmodule Policy do
    def authorize(:observe_telemetry, _, _, %{table: table}) do
      if :ets.lookup(table, :deny) == [], do: :allow, else: :deny
    end

    def authorize(_, _, _, _), do: :allow
  end

  defmodule Operation do
    def execute(envelope, _), do: Loom.Operation.result(envelope, :completed, %{})
  end

  defp instance(enabled) do
    table = :ets.new(:telemetry_permission, [:public, :set])

    i =
      start_supervised!(
        {Loom,
         id: "private-instance",
         storage: :ets,
         telemetry: enabled,
         authorization: %{module: Policy, options: %{table: table}},
         operations: %{
           {"fixture.draft", "1"} => %{module: Operation, options: %{}, effect: :read_only}
         }}
      )

    context = %{
      schema_version: 1,
      scope: %{application: "private-app", tenant: "private-tenant", resource: "private-resource"},
      actor: %{id: "private-actor", authority_ref: "private-grant"}
    }

    {i, context, table}
  end

  test "native counters include real accepted submission and replay without exporting identity" do
    {i, c, table} = instance(true)
    definition = Loom.Testing.fixture()
    definition = %{definition | steps: [hd(definition.steps)]}

    command =
      Loom.Workflow.submission(definition, "private-command", "private-run", %{
        "secret" => "private-payload"
      })

    assert {:ok, %{workflow_id: id} = receipt} = Loom.submit(i, c, command)
    assert {:ok, _} = Loom.Testing.await_status(i, c, id, :completed)
    assert {:ok, ^receipt} = Loom.submit(i, c, command)
    assert {:ok, view} = Loom.telemetry(i, c)
    assert Enum.find(view.series, &(&1.operation == :submit)).ok_count == 2
    assert length(view.series) == 20
    assert {:ok, text} = Loom.Telemetry.prometheus(i, c)

    assert text =~
             "loom_api_requests_total{category=\"control\",operation=\"submit\",outcome=\"ok\"} 2\n"

    assert text =~ "# TYPE loom_api_duration_seconds histogram\n"

    assert text =~
             "loom_api_duration_seconds_bucket{category=\"control\",operation=\"submit\",le=\"+Inf\"} 2\n"

    assert String.ends_with?(text, "\n")
    refute text =~ "private-"
    refute text =~ id
    samples = text |> String.split("\n", trim: true) |> Enum.reject(&String.starts_with?(&1, "#"))
    keys = Enum.map(samples, &(String.split(&1, " ") |> hd()))
    assert length(keys) == length(Enum.uniq(keys))
    assert length(samples) == 1 + 20 * 16
    assert byte_size(text) < 65536
    assert Loom.Telemetry.content_type() == "text/plain; version=0.0.4; charset=utf-8"
    assert {:ok, after_scrape} = Loom.telemetry(i, c)
    assert after_scrape.series == view.series
    :ets.insert(table, {:deny, true})
    assert {:error, %{code: :forbidden}} = Loom.telemetry(i, c)
    assert {:error, %{code: :forbidden}} = Loom.Telemetry.prometheus(i, c)
  end

  test "disabled and stopped instances cannot export invented zero samples" do
    {i, c, _} = instance(false)
    assert {:ok, %{status: :not_configured, series: []}} = Loom.telemetry(i, c)
    assert {:error, %{code: :not_configured}} = Loom.Telemetry.prometheus(i, c)
    GenServer.stop(i)
    assert {:error, %{code: :unavailable}} = Loom.Telemetry.prometheus(i, c)
  end
end
