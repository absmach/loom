defmodule Loom.Instance do
  @moduledoc """
  Starts the native Loom supervisor in a host's supervision tree.

  `:id` is a persistent binary namespace; `:name` is an optional OTP process name.
  Use distinct IDs for independent instances and one active owner per namespace.
  All remaining options follow the native instance configuration. Mnesia is the
  default; `storage: :ets` is ephemeral. Startup does not grant execution authority.
  """

  def child_spec(options) do
    options = Map.new(options)

    %{
      id: {__MODULE__, Map.fetch!(options, :id)},
      start: {__MODULE__, :start_link, [options]},
      type: :supervisor,
      restart: :permanent,
      shutdown: :infinity
    }
  end

  def start_link(options) do
    {name, native} = Map.pop(Map.new(options), :name)

    case name do
      nil -> :loom_instance.start_link(native)
      name when is_atom(name) -> :loom_instance.start_link({:local, name}, native)
      {:global, _} = name -> :loom_instance.start_link(name, native)
      {:via, _, _} = name -> :loom_instance.start_link(name, native)
      _ -> {:error, :invalid_instance_name}
    end
  end
end
