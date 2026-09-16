defmodule Loom do
  @moduledoc """
  Elixir facade for Loom's native Control API and Events and Query API.

  Instances are host-supervised PIDs or OTP names. Context is a trusted host-built
  map with `schema_version`, `scope` and `actor`; it is never inferred from a
  workflow payload. Schema fields use fixed atoms and JSON objects use binary keys.
  All command methods retain explicit command IDs and expected revisions.
  """

  @type instance :: GenServer.server()
  @type context :: map()
  @type result :: {:ok, map()} | {:error, map()}

  defdelegate child_spec(options), to: Loom.Instance
  defdelegate start_link(options), to: Loom.Instance

  @spec submit(instance(), context(), map()) :: result()
  def submit(instance, context, command),
    do: call(fn -> :loom_control.submit(instance, context, command) end)

  @spec decide_gate(instance(), context(), map()) :: result()
  def decide_gate(instance, context, command),
    do: call(fn -> :loom_control.decide_gate(instance, context, command) end)

  @spec cancel(instance(), context(), map()) :: result()
  def cancel(instance, context, command),
    do: call(fn -> :loom_control.cancel(instance, context, command) end)

  @spec get(instance(), context(), binary()) :: result()
  def get(instance, context, workflow_id),
    do:
      call(fn ->
        :loom_query.get(instance, context, %{schema_version: 1, workflow_id: workflow_id})
      end)

  @spec list(instance(), context(), keyword()) :: result()
  def list(instance, context, options \\ []) do
    query = Map.merge(%{schema_version: 1, after_id: "", limit: 50}, Map.new(options))
    call(fn -> :loom_query.list(instance, context, query) end)
  end

  @spec events(instance(), context(), binary(), keyword()) :: result()
  def events(instance, context, workflow_id, options \\ []) do
    query = Map.merge(%{schema_version: 1, after_sequence: 0, limit: 100}, Map.new(options))

    call(fn ->
      :loom_query.events(instance, context, Map.put(query, :workflow_id, workflow_id))
    end)
  end

  @doc """
  Starts a linked event subscription for the caller. Acknowledge each batch with
  `Loom.Subscription.ack/2`. See `Loom.Subscription` for delivery and recovery rules.
  """
  def subscribe(instance, context, workflow_id, options \\ []) do
    options = options |> Map.new() |> Map.put_new(:subscriber, self())

    Loom.Subscription.start_link(
      Map.merge(options, %{instance: instance, context: context, workflow_id: workflow_id})
    )
  end

  # A stopped/restarting instance is an expected lifecycle condition. Protocol
  # errors remain native maps; programmer exceptions are deliberately not hidden.
  defp call(fun) do
    fun.()
  catch
    :exit, _ -> {:error, %{schema_version: 1, code: :unavailable}}
    # The supervisor-owned ETS store can disappear during a concurrent stop.
    :error, :badarg -> {:error, %{schema_version: 1, code: :unavailable}}
  end
end
