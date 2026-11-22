defmodule Loom.Journal do
  @moduledoc """
  Durable sub-steps inside a journaled operation (agent step contract).

  Register the operation with `journaled: true`. That is your attestation that every
  external effect of the operation goes through `step/5`. Inside `execute/2`:

      def execute(envelope, options) do
        {:ok, plan} = Loom.Journal.step(options, "plan", :billable, envelope.input, fn ->
          {:ok, MyLLM.plan(envelope.input)}
        end)
        ...
      end

  A completed or failed entry recorded by an earlier attempt of the same step is
  returned without running `fun`, so a retried or recovered attempt skips work it
  already did. `fun` returns `{:ok, result}` or `{:error, result}`; both are recorded
  (JSON values, `:null` for null, at most 64 KiB each and 1 MiB per step, 256 entries).
  Keys must be stable and unique within the step; asking for a recorded key with a
  different effect or input returns `journal_divergence`.

  If the worker is lost and every open entry is `:read_only` or
  `:idempotent_mutation`, the engine starts the next attempt automatically. An open
  `:billable` or `:uncertain_mutation` entry suspends the run for inspection. A
  raise inside `fun` leaves the entry open.
  """

  @doc "Run or reuse one journaled sub-step. See the module documentation."
  def step(options, key, effect, input \\ :null, fun) when is_function(fun, 0) do
    case Map.get(options, :loom_journal) do
      journal when is_function(journal, 1) ->
        case journal.(%{action: :begin_entry, key: key, effect: effect, input: input}) do
          {:ok, %{state: :completed, result: result}} -> {:ok, result}
          {:ok, %{state: :failed, result: result}} -> {:error, result}
          {:ok, %{state: :new}} -> run(journal, key, fun)
          error -> error
        end

      _ ->
        {:error, %{schema_version: 1, code: :journal_not_enabled}}
    end
  end

  defp run(journal, key, fun) do
    {outcome, result} =
      case fun.() do
        {:ok, result} -> {:completed, result}
        {:error, result} -> {:failed, result}
      end

    case journal.(%{action: :commit, key: key, outcome: outcome, result: result}) do
      {:ok, _} -> if outcome == :completed, do: {:ok, result}, else: {:error, result}
      error -> error
    end
  end
end
