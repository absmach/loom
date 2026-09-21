defmodule Loom.MeasurementsTest do
  use ExUnit.Case, async: true

  defmodule Policy do
    def authorize(action, _, _, %{table: table}),
      do: if(:ets.member(table, action), do: :deny, else: :allow)
  end

  defmodule Operation do
    def execute(envelope, options) do
      counters = [%{name: "input_tokens", unit: "tokens", value: 0}]
      report = %{schema_version: 1, status: :reported, counters: counters}
      {:ok, %{duplicate: false}} = Loom.Measurements.report(options, report)
      {:ok, %{duplicate: true}} = Loom.Measurements.report(options, report)
      Loom.Operation.result(envelope, :completed, %{})
    end
  end

  test "SDK exposes durable zero, missing fields, authority and bounded workflow totals" do
    table = :ets.new(:measurements_policy, [:public])

    instance =
      start_supervised!(
        {Loom,
         [
           id: "measurements-#{System.unique_integer([:positive])}",
           storage: :ets,
           authorization: %{module: Policy, options: %{table: table}},
           operations: %{
             {"fixture.draft", "1"} => %{module: Operation, options: %{}, effect: :read_only}
           }
         ]}
      )

    context = %{
      schema_version: 1,
      scope: %{application: "sdk", tenant: "test", resource: "r"},
      actor: %{id: "operator", authority_ref: "grant"}
    }

    definition = Loom.Testing.fixture()
    definition = %{definition | steps: [hd(definition.steps)]}

    {:ok, %{workflow_id: id}} =
      Loom.submit(
        instance,
        context,
        Loom.Workflow.submission(definition, "report", "report", %{})
      )

    {:ok, run} = Loom.Testing.await_status(instance, context, id, :completed)

    assert {:ok, %{measurements: %{status: :reported, counters: [%{value: 0}]}}} =
             Loom.attempt(instance, context, id, "draft", hd(hd(run.steps).attempts).attempt_id)

    metrics = [%{name: "input_tokens", unit: "tokens"}, %{name: "output_tokens", unit: "tokens"}]
    assert {:ok, %{metrics: [known, unknown]}} = Loom.measurements(instance, context, id, metrics)
    assert known.total_value == 0
    assert known.complete
    assert unknown.total_value == :null
    assert unknown.unknown_count == 1

    assert {:error, %{code: :invalid_input}} =
             Loom.measurements(instance, context, id, metrics, attempt_scan_limit: 0)

    :ets.insert(table, {:read})
    assert {:error, %{code: :forbidden}} = Loom.measurements(instance, context, id, metrics)
  end

  test "unavailable or failing reporting callbacks cannot manufacture a successful report" do
    report = %{schema_version: 1, status: :unknown, counters: []}
    assert {:error, %{code: :measurements_disabled}} = Loom.Measurements.report(%{}, report)

    assert {:error, %{code: :measurement_callback_failed}} =
             Loom.Measurements.report(%{loom_measurements: fn _ -> raise "PRIVATE" end}, report)
  end
end
