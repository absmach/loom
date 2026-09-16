defmodule DashboardHost.Operation do
  @behaviour Loom.Operation
  def execute(envelope, _) do
    input = envelope.input["workflow"]
    Process.sleep(input["delay_ms"] || 0)

    case {envelope.operation, input["mode"]} do
      {"fixture.draft", "fail"} ->
        Loom.Operation.result(envelope, :failed, %{
          "reason" => "The source document is missing a required section."
        })

      {"fixture.draft", _} ->
        Loom.Operation.result(envelope, :completed, %{
          "title" => input["title"] || "A draft",
          "draft" => "A clear first draft, ready for review.",
          "version" => "draft-v1"
        })

      {"fixture.review", _} ->
        Loom.Operation.result(envelope, :completed, %{
          "approved" => true,
          "checks" => ["structure", "completeness"],
          "candidate" => envelope.input["dependencies"]["draft"]
        })
    end
  end
end
