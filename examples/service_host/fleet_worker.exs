# Independent VM: run from packages/loom_client. No engine modules are loaded.
defmodule ServiceFleetAdapter do
  alias Loom.Client.Worker.Runtime

  def execute(e, control, %{directory: directory}) do
    true = Runtime.allowed?(control)
    workflow = e["input"]["workflow"]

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

      if workflow["pause_after_effect"] == true and e["operation"] == "fixture.draft" do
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

  defp result(e, outcome),
    do: %{
      "outcome" => outcome,
      "output" => %{"mode" => e["input"]["workflow"]["mode"]},
      "receipt_ref" => "fixture:" <> e["operation_id"]
    }
end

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
    operations:
      Map.new(
        ["fixture.draft", "fixture.review"],
        &{{&1, "1"}, {ServiceFleetAdapter, %{directory: directory}}}
      )
  )

File.write!(System.fetch_env!("LOOM_FLEET_READY"), "ready")

receive do
  :stop -> :ok
end
