# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Independent VM: run from packages/loom_client. No engine modules are loaded.
defmodule ServiceFleetAdapter do
  alias Loom.Client.Worker.Runtime

  def execute(e, control, %{directory: directory}) do
    true = Runtime.allowed?(control)
    workflow = e["input"]["workflow"]

    if e["loop"] do
      {:ok, _} = Runtime.reserve_usage(control, e["operation_id"], 10, 10)

      {:ok, _} =
        Runtime.capture_usage(control, e["operation_id"], 7, 6, "fixture:" <> e["operation_id"])
    end

    if e["traceparent"],
      do: :loom_trace.span(true, :undefined, "fixture.downstream", :parent, fn -> :ok end)

    if workflow["hold_until_cancel"] do
      File.write!(
        Path.join(directory, "holding.json"),
        Jason.encode!(%{"attempt_id" => e["attempt_id"]}),
        [:sync]
      )

      receive do
        {:loom_worker_cancel, _} ->
          File.write!(
            Path.join(directory, "cleaned.json"),
            Jason.encode!(%{"attempt_id" => e["attempt_id"]}),
            [:sync]
          )

          result(e, "cancelled")
      end
    else
      result = result(e, "completed")
      bytes = Jason.encode!(%{"operation_id" => e["operation_id"], "result" => result})
      :ok = File.write(effect(directory, e), bytes, [:exclusive, :sync])

      if (workflow["pause_after_effect"] == true and e["operation"] == "fixture.draft") or
           (workflow["pause_loop"] == true and e["operation"] == "fixture.generate" and
              e["loop"]["iteration"] == 2) do
        # The qualification kills this VM here. Recovery reads the effect receipt.
        receive do
          :finish -> :ok
        end
      end

      result
    end
  end

  def recover(e, %{directory: directory}) do
    case File.read(effect(directory, e)) do
      {:ok, bytes} -> Jason.decode!(bytes)["result"]
      _ -> :unknown
    end
  end

  defp effect(directory, e),
    do:
      Path.join(
        directory,
        Base.encode16(:crypto.hash(:sha256, e["operation_id"]), case: :lower) <> ".effect"
      )

  defp result(e, outcome) do
    result = %{
      "outcome" => outcome,
      "output" => %{"mode" => e["input"]["workflow"]["mode"]},
      "receipt_ref" => "fixture:" <> e["operation_id"],
      "usage_microunits" => 0
    }

    if e["loop"] && e["loop"]["phase"] == "verify" do
      n = e["loop"]["iteration"]
      digest = Base.encode16(:crypto.hash(:sha256, Integer.to_string(n)), case: :lower)

      Map.put(result, "progress", %{
        "candidate_digest" => digest,
        "progress_digest" => digest,
        "decision" => if(n >= 2, do: "satisfied", else: "repair")
      })
    else
      result
    end
  end
end

# Only the optional standard OTel SDK is loaded into this independent client VM.
if sdk = System.get_env("LOOM_TRACE_SDK_EBIN") do
  Code.prepend_path(sdk)
  Code.require_file(Path.join(__DIR__, "lib/service_host/trace_fixture.ex"))
  ServiceHost.TraceFixture.start()
end

false = Code.ensure_loaded?(:loom_control)
false = Code.ensure_loaded?(:loom_store)

directory = System.fetch_env!("LOOM_FLEET_EFFECTS")
File.mkdir_p!(directory)

client = %{
  url: System.fetch_env!("LOOM_FIXTURE_URL"),
  token: fn -> System.fetch_env!("LOOM_WORKER_TOKEN") end
}

{:ok, _} =
  Loom.Client.Worker.Runtime.start_link(
    name: ServiceFleetWorker,
    client: client,
    directory: System.fetch_env!("LOOM_FLEET_JOURNAL"),
    concurrency: 2,
    tracing: System.get_env("LOOM_TRACE_FILE") != nil,
    operations:
      Map.new(
        ["fixture.draft", "fixture.review", "fixture.generate", "fixture.verify"],
        &{{&1, "1"}, {ServiceFleetAdapter, %{directory: directory}}}
      )
  )

File.write!(System.fetch_env!("LOOM_FLEET_READY"), "ready")

receive do
  :stop -> :ok
end
