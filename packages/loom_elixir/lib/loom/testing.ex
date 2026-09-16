defmodule Loom.Testing do
  @moduledoc """
  Bounded polling helpers for host integration tests. No authorization is installed
  by these helpers; tests supply their own explicit policy and operation registry.
  """

  @doc "Loads the shared deterministic draft/review/gate definition. It grants no authority."
  def fixture do
    path =
      :filename.join([:code.priv_dir(:loom_elixir), ~c"fixtures", ~c"embedded_workflow.term"])

    {:ok, [definition]} = :file.consult(path)
    definition
  end

  def await_status(instance, context, workflow_id, expected, options \\ []) do
    timeout = Keyword.get(options, :timeout, 5_000)
    interval = Keyword.get(options, :interval, 10)

    if not (is_integer(timeout) and timeout >= 0 and is_integer(interval) and interval > 0),
      do: raise(ArgumentError, "timeout must be nonnegative and interval must be positive")

    deadline = System.monotonic_time(:millisecond) + timeout
    await(instance, context, workflow_id, expected, deadline, interval)
  end

  defp await(instance, context, id, expected, deadline, interval) do
    case Loom.get(instance, context, id) do
      {:ok, %{status: ^expected} = snapshot} ->
        {:ok, snapshot}

      {:error, _} = error ->
        error

      {:ok, snapshot} ->
        remaining = deadline - System.monotonic_time(:millisecond)

        if remaining <= 0 do
          {:error, %{schema_version: 1, code: :await_timeout, last_status: snapshot.status}}
        else
          Process.sleep(min(interval, remaining))
          await(instance, context, id, expected, deadline, interval)
        end
    end
  end
end
