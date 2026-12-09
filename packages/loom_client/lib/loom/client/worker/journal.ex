# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Client.Worker.Journal do
  @moduledoc """
  Bounded JSON command journal for a single Linux worker runtime. An OS flock
  excludes other VMs. Keep this directory on persistent storage. Files are synced
  before atomic replacement; host storage must provide its own power-loss guarantees.
  Contains envelopes/results, so protect the directory as application data.
  """
  use GenServer
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: opts[:journal])
  def records(server), do: GenServer.call(server, :records)

  @doc "Durably rotate a bounded maintenance page, so unresolved entries cannot starve later records."
  def page(server, limit), do: GenServer.call(server, {:page, limit})
  def put(server, entry), do: GenServer.call(server, {:put, entry})
  def delete(server, id), do: GenServer.call(server, {:delete, id})
  @impl true
  def init(opts) do
    dir = Path.expand(Keyword.fetch!(opts, :directory))
    File.mkdir_p!(dir)
    File.chmod!(dir, 0o700)
    flock = System.find_executable("flock") || raise "worker journal requires flock"
    cat = System.find_executable("cat") || raise "worker journal requires cat"

    port =
      Port.open({:spawn_executable, flock}, [
        :binary,
        :exit_status,
        args: ["-n", "-F", Path.join(dir, "owner.lock"), cat]
      ])

    true = Port.command(port, "locked\n")

    receive do
      {^port, {:data, "locked\n"}} -> :ok
      {^port, {:exit_status, _}} -> raise "worker journal is already owned"
    after
      2000 ->
        Port.close(port)
        raise "worker journal lock unavailable"
    end

    file = Path.join(dir, "journal.json")

    binding = %{
      "url" => String.trim_trailing(opts[:client].url, "/"),
      "worker" => to_string(opts[:name])
    }

    entries =
      case File.read(file) do
        {:error, :enoent} ->
          %{}

        {:ok, bytes} when byte_size(bytes) <= 16_777_216 ->
          %{"binding" => ^binding, "entries" => entries} = Jason.decode!(bytes)
          true = is_map(entries) and map_size(entries) <= 128
          entries

        _ ->
          raise "invalid worker journal"
      end

    cursor =
      case File.read(file) do
        {:ok, bytes} -> Jason.decode!(bytes)["cursor"] || ""
        _ -> ""
      end

    state = %{file: file, binding: binding, entries: entries, lock: port, cursor: cursor}
    persist(state)
    {:ok, state}
  end

  @impl true
  def format_status(status), do: Map.put(status, :state, :redacted)
  @impl true
  def handle_call(:records, _, s), do: {:reply, Map.values(s.entries), s}

  def handle_call({:page, limit}, _, s) when is_integer(limit) and limit in 1..128 do
    ids = s.entries |> Map.keys() |> Enum.sort()
    {before, after_cursor} = Enum.split_while(ids, &(&1 <= s.cursor))
    selected = Enum.take(after_cursor ++ before, limit)
    next = %{s | cursor: List.last(selected) || ""}
    persist(next)
    {:reply, Enum.map(selected, &Map.fetch!(s.entries, &1)), next}
  end

  def handle_call({:put, entry}, _, s) do
    id = entry["identity"]["attempt_id"]
    true = is_binary(id)
    entries = Map.put(s.entries, id, entry)

    if map_size(entries) > 128 do
      {:reply, {:error, :journal_full}, s}
    else
      next = %{s | entries: entries}
      persist(next)
      {:reply, :ok, next}
    end
  end

  def handle_call({:delete, id}, _, s) do
    next = %{s | entries: Map.delete(s.entries, id)}
    persist(next)
    {:reply, :ok, next}
  end

  @impl true
  def handle_info({port, {:exit_status, _}}, %{lock: port} = s),
    do: {:stop, :journal_lock_lost, s}

  @impl true
  def terminate(_, s) do
    if Port.info(s.lock), do: Port.close(s.lock)
  end

  defp persist(s) do
    bytes = Jason.encode!(%{"binding" => s.binding, "entries" => s.entries, "cursor" => s.cursor})
    true = byte_size(bytes) <= 16_777_216
    tmp = s.file <> ".next"
    {:ok, file} = :file.open(String.to_charlist(tmp), [:write, :binary, :raw])

    try do
      :ok = :file.write(file, bytes)
      :ok = :file.sync(file)
    after
      :file.close(file)
    end

    File.chmod!(tmp, 0o600)
    File.rename!(tmp, s.file)
  end
end
