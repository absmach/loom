defmodule DashboardHost.Operation do
  @behaviour Loom.Operation
  @impl true
  def execute(envelope, options) do
    input = envelope.input["workflow"]

    if input["mode"] == "burst" and envelope.operation == "fixture.draft" do
      for n <- 1..80 do
        Loom.Activity.emit(options, %{
          schema_version: 1,
          kind: :log,
          level: :info,
          text: "burst #{n}"
        })
      end
    end

    if input["mode"] == "stream" and envelope.operation == "fixture.draft", do: stream(options)
    Process.sleep(input["delay_ms"] || 0)

    case {envelope.operation, input["mode"]} do
      {"fixture.effect", "external"} ->
        DashboardHost.EffectReceipts.start(envelope)

        Loom.Operation.result(envelope, :uncertain, %{
          "reason" => "The external operation is still running."
        })

      {"fixture.effect", "uncertain"} ->
        DashboardHost.EffectReceipts.start(envelope)

        DashboardHost.EffectReceipts.commit(envelope, %{
          "draft" => "Recovered draft",
          "version" => "draft-v1"
        })

        Loom.Operation.result(envelope, :uncertain, %{
          "reason" => "The original response was lost."
        })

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

  @impl true
  def inspect(envelope, _) do
    DashboardHost.EffectReceipts.lookup(envelope) ||
      Loom.Operation.result(envelope, :uncertain, %{"reason" => "No host receipt is available."})
  end

  @impl true
  def cancel(envelope, _request, _options), do: DashboardHost.EffectReceipts.cancel(envelope)

  defp stream(options) do
    # Fixed process fixture, independent of Loom Code and any paid provider.
    script =
      "import signal,time\nsignal.signal(signal.SIGPIPE, signal.SIG_DFL)\nfor n in range(12):\n print('progress %02d fixture-secret' % n, flush=True)\n time.sleep(0.25)\n"

    executable =
      System.find_executable("python3") || raise "python3 is required for the stream fixture"

    port =
      Port.open({:spawn_executable, String.to_charlist(executable)}, [
        :binary,
        :exit_status,
        args: [~c"-c", String.to_charlist(script)]
      ])

    buffer =
      Loom.Activity.LineBuffer.new(fn line ->
        Loom.Activity.emit(options, %{
          schema_version: 1,
          kind: :log,
          level: if(String.starts_with?(line, "progress 06"), do: :warning, else: :info),
          text: line
        })
      end)

    try do
      collect(port, buffer)
    after
      try do
        Port.close(port)
      rescue
        ArgumentError -> :ok
      end
    end
  end

  defp collect(port, buffer) do
    receive do
      {^port, {:data, bytes}} -> collect(port, Loom.Activity.LineBuffer.push(buffer, bytes))
      {^port, {:exit_status, 0}} -> Loom.Activity.LineBuffer.finish(buffer)
      {^port, {:exit_status, status}} -> raise "stream fixture exited: #{status}"
    after
      5000 -> raise "stream fixture timed out"
    end
  end
end
