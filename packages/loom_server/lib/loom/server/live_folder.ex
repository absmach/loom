# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.LiveFolder do
  @moduledoc """
  Deploys a folder of workflows (`Loom.Server.Folder`) when the server starts and
  whenever the folder changes, through `Loom.Deployments`.

  The folder is everything this source holds: a file that is removed retires its
  version. A change is deployed once the files have been still for a second, as one
  deployment. A folder with a mistake changes nothing; the mistake is logged and shown
  by `status/1` and `GET /v1/deployments` until it is corrected. A server that starts
  with such a folder serves what was deployed before, and refuses to start when that
  is nothing.

  A folder may be empty, when everything is deployed over the API. Once it has held
  workflows, an empty folder is taken for a mistake, such as a wrong mount, and
  changes nothing.

  The settings for the whole server in `operations.json` (`rate_limits`,
  `circuit_breakers`, `lease_ms`, `max_outstanding`, `restart_recovery`) are read at
  start only; `restart_needed` names those that changed since.

  Options: `:instance`, `:directory`, `:context` (who deploys, for the policy),
  `:settings` (those the instance started with), `:overwrite` (let versions change, for
  development) and `:interval_ms`.
  """
  use GenServer
  require Logger
  alias Loom.Server.Folder

  @source "folder"

  def start_link(options), do: GenServer.start_link(__MODULE__, Map.new(options))

  @doc "What became of the folder last, or `nil` without one."
  def status(instance), do: :persistent_term.get({__MODULE__, instance}, nil)

  @impl true
  def init(options) do
    Process.flag(:trap_exit, true)

    state =
      Map.merge(
        %{overwrite: false, interval_ms: 1_000, files: %{}, seen: nil, deployed: nil},
        options
      )

    files = fingerprint(state.directory, %{})
    print = contents(files)
    state = %{state | files: files}
    :persistent_term.erase({__MODULE__, state.instance})

    case deploy(state) do
      {:ok, _} ->
        {:ok, tick(%{state | seen: print, deployed: print})}

      {:refused, message} ->
        if Loom.Deployments.active(state.instance) == %{},
          do: {:stop, {:workflows_refused, message}},
          else: {:ok, tick(%{state | seen: print, deployed: print})}

      :unavailable ->
        {:stop, :postgres_unavailable}
    end
  end

  @impl true
  def handle_info(:check, state) do
    files = fingerprint(state.directory, state.files)
    print = contents(files)
    state = %{state | files: files}

    cond do
      print == state.deployed ->
        {:noreply, tick(%{state | seen: print})}

      # Still being written: look again when it has been the same twice.
      print != state.seen ->
        {:noreply, tick(%{state | seen: print})}

      true ->
        case deploy(state) do
          :unavailable -> {:noreply, tick(state)}
          _ -> {:noreply, tick(%{state | deployed: print})}
        end
    end
  end

  def handle_info(_, state), do: {:noreply, state}

  @impl true
  def terminate(_, state), do: :persistent_term.erase({__MODULE__, state.instance})

  defp tick(state) do
    Process.send_after(self(), :check, state.interval_ms)
    state
  end

  # The content of the files, by hash. One whose times, size and inode are unchanged
  # is not read again, unless it changed so recently that it may have changed once
  # more within the same second, the resolution of those times.
  defp fingerprint(directory, known) do
    now = System.os_time(:second)

    Map.new(Path.wildcard(Path.join(directory, "*.json")), fn file ->
      with {:ok, stat} <- File.stat(file, time: :posix),
           print = {stat.mtime, stat.ctime, stat.size, stat.inode},
           {:read, _} <- unchanged(known[file], print, now),
           {:ok, content} <- File.read(file) do
        {file, {print, now, :crypto.hash(:sha256, content)}}
      else
        {:same, entry} -> {file, entry}
        {:error, reason} -> {file, {reason, now, reason}}
      end
    end)
  end

  defp unchanged({{mtime, ctime, _, _} = print, read_at, _} = entry, print, _)
       when read_at > mtime + 1 and read_at > ctime + 1,
       do: {:same, entry}

  defp unchanged(_, _, _), do: {:read, nil}

  defp contents(files), do: Map.new(files, fn {file, {_, _, hash}} -> {file, hash} end)

  defp deploy(state) do
    folder = Folder.load!(state.directory, empty: not holds_any?(state))

    result =
      Loom.Deployments.deploy(
        state.instance,
        state.context,
        @source,
        Map.values(folder.workflows),
        operations: folder.configured,
        default: Folder.default(),
        replace: true,
        overwrite: state.overwrite
      )

    case result do
      {:ok, result} ->
        restart = restart_needed(folder.settings, state.settings)
        report(result, restart)
        status(state, %{status: :deployed, problems: [], restart_needed: restart})
        {:ok, result}

      {:error, %{code: :deployment_refused, problems: problems}} ->
        refuse(state, Enum.map(problems, &sentence/1))

      {:error, %{code: :unavailable}} ->
        :unavailable

      {:error, error} ->
        refuse(state, [inspect(error)])
    end
  rescue
    error in [ArgumentError, File.Error] -> refuse(state, [Exception.message(error)])
  end

  defp holds_any?(state) do
    case Loom.Deployments.list(state.instance, state.context) do
      {:ok, %{workflows: workflows}} -> Enum.any?(workflows, &(@source in &1.sources))
      _ -> true
    end
  end

  defp refuse(state, messages) do
    Logger.error(
      "The workflows folder was not deployed; what was deployed before stays. " <>
        Enum.join(messages, " ")
    )

    status(state, %{status: :refused, problems: messages, restart_needed: []})
    {:refused, Enum.join(messages, " ")}
  end

  defp status(state, status) do
    :persistent_term.put(
      {__MODULE__, state.instance},
      Map.put(status, :at_unix_ms, System.os_time(:millisecond))
    )
  end

  defp report(result, restart) do
    names = fn rows -> Enum.map_join(rows, ", ", &"#{&1.name}@#{&1.version}") end
    if result.deployed != [], do: Logger.info("Deployed #{names.(result.deployed)}")
    if result.retired != [], do: Logger.info("Retired #{names.(result.retired)}")

    if restart != [],
      do:
        Logger.warning(
          "operations.json: a change of #{Enum.join(restart, ", ")} takes effect at the next start"
        )
  end

  defp restart_needed(now, started) do
    for key <- Enum.sort(Enum.uniq(Map.keys(now) ++ Map.keys(started))),
        now[key] != started[key],
        do: key
  end

  @doc "A problem of a refused deployment, in a sentence."
  def sentence(%{problem: :version_changed} = p),
    do:
      "#{p.name} version #{p.version} was deployed with other content; " <>
        "give the changed workflow a new definition_version."

  def sentence(%{problem: :operation_changed} = p),
    do:
      "#{p.operation}@#{p.version} was deployed with another #{Enum.join(p.fields, " and ")}, " <>
        "which runs rely on; use a new operation version."

  def sentence(%{problem: :invalid_definition, name: name} = p),
    do: "#{name} version #{p.version} is not valid: #{inspect(p.detail)}."

  def sentence(%{limit: limit} = p),
    do: "#{p.problem}: the limit is #{limit}."

  def sentence(p), do: "#{inspect(p)}."
end
