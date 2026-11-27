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

  @doc """
  Injects a fault into an instance started with `fault_injection: true` (the
  failure test kit). The engine then behaves as if the failure happened at that
  exact point, for embedded operations and remote workers in every SDK alike.
  Each fault fires `times:` times (default 1), on attempt `attempt:` (default 1)
  of a step, optionally only in `workflow_id:` or `step:`.

    * `%{kind: :crash, key: key, at: :before_call | :after_call | :after_commit}`
      kills the attempt at journaled call `key`: before its effect runs; after
      the effect ran but before its result is recorded (the classic "worker died
      after charging"); or after the result was recorded but before the worker
      heard back. An embedded attempt's process exits; a remote attempt loses its
      lease and its worker is told `lease_expired`.
    * `%{kind: :outcome, step: id, outcome: :uncertain | :failed}` replaces what
      the attempt reported: `:uncertain` as if the result was lost after the work
      happened, `:failed` as a retryable failure (`"reason" => "fault_injected"`).
    * `%{kind: :lose_lease, step: id}`: a remote attempt's lease expires as soon
      as its worker starts it, so the worker runs on as a zombie whose later calls
      are refused while the step recovers.
    * `%{kind: :partition, duration_ms: ms}`: every remote worker request fails
      with `unavailable` for `ms` of the Loom clock (use `Loom.Clock.virtual/0`
      to control it).

  Returns `{:ok, %{fault_id: id}}`, or `{:error, %{code: :fault_injection_disabled}}`
  on an instance without the option.
  """
  def inject_fault(instance, fault) when is_map(fault),
    do: :loom_fault.inject(instance, fault)

  @doc "The instance's injected faults, each with how often it `fired`."
  def faults(instance) do
    {:ok, faults} = :loom_fault.list(instance)
    faults
  end

  @doc "Removes every fault injected into the instance."
  def clear_faults(instance), do: :loom_fault.clear(instance)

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
