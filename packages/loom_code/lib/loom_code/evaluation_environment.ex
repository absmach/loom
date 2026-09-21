defmodule Loom.Code.EvaluationEnvironment do
  @moduledoc false

  # Capture a bounded inventory at execution time, never during inspection.
  # These observations do not establish a complete or immutable environment.
  def capture(worktree, config) do
    runtime = [
      entry("runtime", "Erlang/OTP", System.otp_release()),
      entry("runtime", "Elixir", System.version()),
      entry("dependency", "Loom Code", Application.spec(:loom_code, :vsn) |> to_string())
    ]

    Enum.filter(runtime ++ git(worktree, config), fn item ->
      value = item["version"]
      is_binary(value) and String.valid?(value) and byte_size(value) in 1..160
    end)
  end

  defp git(worktree, config) do
    command =
      Loom.Code.Repository.runtime(worktree, config)
      |> Map.put(:timeout_ms, min(config.timeout_ms, 1000))
      |> Map.put(:max_output_bytes, 256)

    case Loom.Code.Process.run("git", ["--version"], command) do
      {:ok, %{output: "git version " <> version}} ->
        [entry("tool", "Git", String.trim(version))]

      _ ->
        []
    end
  rescue
    _ -> []
  end

  defp entry(kind, name, version),
    do: %{"kind" => kind, "name" => name, "version" => version, "source" => "observed"}
end
