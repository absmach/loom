# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.Dev do
  @moduledoc """
  A local development server: one command, no database, no credentials to set up.

      cd packages/loom_server
      mix loom.serve --workflows ../../my-app/workflows --skip-time

  It starts a Loom instance on in-memory storage and the HTTP API, and serves the
  workflows in that folder (`Loom.Server.Folder`). `Loom.Server.Service` serves the
  same folder durably.

  Two bearer tokens are accepted: `dev` for applications and `dev-worker` for
  workers, in one scope. Every request is allowed. The clock is virtual
  (`Loom.Clock`): `POST /v1/dev/time/advance` with `{"ms": n}` moves it forward and
  `POST /v1/dev/time/skip` jumps to the next timer, so sleeps, wait timeouts,
  retry backoffs and deadlines pass at once; `--skip-time` skips automatically
  while every active run waits on a sleep or backoff alone (a run waiting for a
  signal, event or approval pauses skipping). Everything is lost when the server stops.

  Faults can be injected to test failure handling from any SDK
  (`Loom.Testing.inject_fault/2`): `POST /v1/dev/faults` with, for example,
  `{"kind": "crash", "key": "charge", "at": "after_call"}`, `GET /v1/dev/faults`
  lists them with how often each fired, and `POST /v1/dev/faults/clear` removes them.

  Development only: never expose it beyond the loopback interface.
  """

  @scope %{application: "dev", tenant: "dev", resource: "dev"}

  defmodule Policy do
    @moduledoc false
    def authorize(_, _, _, _), do: :allow
  end

  @doc """
  The children to supervise: the instance, the HTTP listener and, with
  `skip_time: true`, automatic time skipping. Options: `:workflows` (directory),
  `:port` (default 7070), `:skip_time`, `:name` (instance name).
  """
  def children(options) do
    directory = Keyword.fetch!(options, :workflows)
    # A mistake is reported here, before anything starts.
    folder = Loom.Server.Folder.load!(directory)
    name = Keyword.get(options, :name, Loom.Server.Dev.Instance)
    Loom.Clock.virtual()

    [
      {Loom,
       Keyword.merge(Keyword.delete(folder.instance, :operations),
         id: "dev-#{System.unique_integer([:positive])}",
         name: name,
         storage: :ets,
         authorization: %{module: Policy, options: %{}},
         fault_injection: true
       )},
      {Loom.Server.LiveFolder,
       instance: name,
       directory: directory,
       settings: folder.settings,
       context: context("folder"),
       overwrite: true},
      {Loom.Server,
       instance: name,
       workflows: %{},
       deployments: true,
       dev: true,
       http: [port: Keyword.get(options, :port, 7070)],
       authenticate: &authenticate/1}
    ] ++ if(Keyword.get(options, :skip_time, false), do: [Loom.Clock.auto_skip(name)], else: [])
  end

  @fault_atoms %{
    "kind" => ~w(crash outcome lose_lease partition),
    "at" => ~w(before_call after_call after_commit),
    "outcome" => ~w(uncertain failed)
  }
  @fault_text ~w(key step workflow_id)
  @fault_counts ~w(attempt times duration_ms)

  @doc "A fault from its JSON form (`POST /v1/dev/faults`)."
  def fault(body) when is_map(body) do
    Enum.reduce_while(body, {:ok, %{}}, fn {field, value}, {:ok, fault} ->
      cond do
        is_map_key(@fault_atoms, field) and value in Map.fetch!(@fault_atoms, field) ->
          {:cont,
           {:ok, Map.put(fault, String.to_existing_atom(field), String.to_existing_atom(value))}}

        field in @fault_text and is_binary(value) ->
          {:cont, {:ok, Map.put(fault, String.to_existing_atom(field), value)}}

        field in @fault_counts and is_integer(value) ->
          {:cont, {:ok, Map.put(fault, String.to_existing_atom(field), value)}}

        true ->
          {:halt, {:error, %{code: :invalid_fault}}}
      end
    end)
  end

  def fault(_), do: {:error, %{code: :invalid_fault}}

  defp authenticate("dev"), do: {:ok, principal("dev", [:application, :operator])}
  defp authenticate("dev-worker"), do: {:ok, principal("dev-worker", [:worker])}
  defp authenticate(_), do: :error

  defp principal(actor, roles),
    do: %{scope: @scope, context: context(actor), roles: roles, workflows: :all}

  defp context(actor),
    do: %{schema_version: 1, scope: @scope, actor: %{id: actor, authority_ref: actor}}
end
