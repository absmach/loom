# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.Service do
  @moduledoc """
  The durable server for a folder of workflows: PostgreSQL, the real clock and real
  credentials, with no Elixir to write. It serves the same folder as the development
  server (`Loom.Server.Folder`); runs survive crashes and restarts. A change of the
  folder is deployed while the server runs (`Loom.Server.LiveFolder`), and an operator
  token can deploy workflows over the API (`Loom.Server.Deployments`).

  It is configured by environment variables:

  | Variable | Meaning |
  | --- | --- |
  | `LOOM_WORKFLOWS` | The workflows folder |
  | `LOOM_APP_TOKEN_FILE` | File with the token applications use |
  | `LOOM_WORKER_TOKEN_FILE` | File with the token workers use |
  | `LOOM_OPERATOR_TOKEN_FILE` | Optional: file with a token that may also deploy workflows, change limits, pause workflows and correct accounting |
  | `LOOM_USERS_FILE` | Optional: the people and agents with a name of their own (`Loom.Server.Users`) |
  | `LOOM_PG_HOST`, `LOOM_PG_DATABASE`, `LOOM_PG_USERNAME` | The database and the runtime role |
  | `LOOM_PG_PASSWORD_FILE` | File with the runtime role's password (or `LOOM_PG_PASSWORD`) |
  | `LOOM_PG_PORT`, `LOOM_PG_POOL_SIZE` | Defaults 5432 and 8 |
  | `LOOM_PG_TLS` | `verify` (default); `local` for a database on loopback without TLS; `off` for one on a private network (loopback, 10/8, 172.16/12, 192.168/16, fc00::/7) without TLS, logged as a warning at every start |
  | `LOOM_PG_CA_FILE` | CA certificate of the database, if not a public one |
  | `LOOM_HTTP_IP`, `LOOM_HTTP_PORT` | Listen address, default 127.0.0.1 and 4117 |
  | `LOOM_APPLICATION_NAME`, `LOOM_ENVIRONMENT` | What the dashboard and `GET /v1/resources` call this server, default `Loom` and `default` |
  | `LOOM_INSTANCE_ID` | Names the runs' namespace in the database, default `loom`. Changing it starts an empty one |
  | `LOOM_RETENTION_DAYS` | Optional: delete finished runs older than this, archiving each first with `LOOM_ARCHIVE_DIR` (`Loom.Server.Retention`) |

  `migrate!/1` prepares the database, with `LOOM_PG_ADMIN_USERNAME` and
  `LOOM_PG_ADMIN_PASSWORD_FILE` (or `LOOM_PG_ADMIN_PASSWORD`). Run it before the first
  start and for every upgrade; the server never migrates.

  **Tokens.** A token is at least 32 characters. Token files are read on every
  request, so replacing one takes effect at once. A file may hold up to eight tokens,
  one per line: to rotate, add the new one, move the clients over, remove the old
  one. A file that is missing or malformed admits nobody. `Policy` then limits what
  each token may do: a worker token only does worker calls, and an application token
  never does, nor does it change server-wide settings.

  **Losing the database** stops the server, which then exits with an error status
  and has to be started again by whatever runs it (Docker, systemd, Kubernetes). One
  server at a time owns an instance ID.
  """

  @scope %{application: "loom", tenant: "default", resource: "default"}
  @roles %{
    "app" => [:application],
    "viewer" => [:application],
    "worker" => [:worker],
    "operator" => [:application, :operator, :accounting, :reporter]
  }
  @token_variables %{
    "app" => "LOOM_APP_TOKEN_FILE",
    "worker" => "LOOM_WORKER_TOKEN_FILE",
    "operator" => "LOOM_OPERATOR_TOKEN_FILE"
  }
  @max_tokens 8

  defmodule Policy do
    @moduledoc """
    What each kind of token may do, checked by the engine for every command, read
    and execution, including schedules and other work that runs later. A context's
    `authority_ref` is the kind; its actor ID is the kind as well, or the user's name.
    """
    @behaviour Loom.Authorization

    # Everything the worker protocol asks for.
    @worker [
      :worker_discover,
      :worker_pending,
      :worker_presence,
      :worker_claim,
      :worker_start,
      :worker_heartbeat,
      :worker_complete,
      :worker_status,
      :worker_journal,
      :worker_stream,
      :runtime_prepare,
      :runtime_bound,
      :runtime_stopped,
      :runtime_status,
      :reserve_usage,
      :capture_usage,
      :usage_status
    ]

    # Reading runs, schedules, triggers, memory and the server's state.
    @viewer [
      :lease_read,
      :list,
      :list_event_triggers,
      :list_schedules,
      :observe_authoring,
      :observe_budget,
      :observe_capacity,
      :observe_circuit_breakers,
      :observe_definition_pause,
      :observe_deployments,
      :observe_executor,
      :observe_executors,
      :observe_operation,
      :observe_pool,
      :observe_rate_limits,
      :observe_resources,
      :observe_sandbox,
      :observe_scores,
      :observe_service,
      :observe_worker,
      :observe_worker_build,
      :observe_workers,
      :observe_workflow_definition,
      :read,
      :read_bulk,
      :read_event_trigger,
      :read_memory,
      :read_schedule
    ]

    # Also changing them, and what the engine does for a run in its owner's name
    # (execute, complete, child_start).
    @app @viewer ++
           [
             :activity_append,
             :answer,
             :bulk_cancel,
             :bulk_retry,
             :bulk_select,
             :call_service,
             :cancel,
             :cancel_effect,
             :cancel_effect_complete,
             :cancel_retry,
             :child_start,
             :complete,
             :correlate_session,
             :execute,
             :gate_decision,
             :lease_activate,
             :lease_prepare,
             :lease_release,
             :manage_event_triggers,
             :manage_schedules,
             :manage_step_cache,
             :pause,
             :publish_event,
             :reattach,
             :reconcile,
             :reconcile_complete,
             :repair,
             :report_measurements,
             :request,
             :reschedule_timer,
             :resolve_step,
             :resume,
             :retry,
             :run_schedule,
             :schedule_retry,
             :score_run,
             :set_breakpoints,
             :settle_usage,
             :signal,
             :submit,
             :submit_complete,
             :submit_operation,
             :trigger_schedule,
             :unpause,
             :write_memory
           ]

    # Changes that reach every run of the server, and accounting.
    @operator [
      :manage_capacity,
      :manage_outstanding_capacity,
      :manage_rate_limits,
      :manage_circuit_breakers,
      :manage_definition_pause,
      :manage_deployments,
      :manage_worker_build,
      :manage_pool,
      :manage_budget,
      :recover_build,
      :correct_usage,
      :report_attempt,
      :observe_telemetry,
      :lifecycle_admin,
      :lifecycle_archive,
      :lifecycle_recovery,
      :lifecycle_accounting
    ]

    @doc """
    Whether a token of `kind` may do `action`: `"app"`, `"worker"`, `"operator"`, or
    `"viewer"` for a user who only reads.
    """
    def allowed?("viewer", action), do: action in @viewer
    def allowed?("worker", action), do: action in @worker
    def allowed?("app", action), do: action in @app
    def allowed?("operator", action), do: action in @app or action in @operator
    # The server itself, deploying its folder. No token is of this kind.
    def allowed?("folder", action), do: action in [:manage_deployments, :observe_deployments]
    def allowed?(_, _), do: false

    @impl true
    def authorize(action, %{scope: scope, actor: %{authority_ref: kind}}, _, %{scope: scope}) do
      if allowed?(kind, action), do: :allow, else: :deny
    end

    def authorize(_, _, _, _), do: :deny
  end

  @doc """
  Start the server as described by `environment`. It stops, with everything in it,
  when the database is lost.

  `dashboard` is a function that takes what a dashboard needs (`:instance` and
  `:users`, the file or `nil`) and returns `{children, plug}`: processes to run beside the
  instance, and a function for the HTTP requests that are not the API's. The
  `loom_service` package has one.
  """
  def start_link(environment \\ System.get_env(), dashboard \\ nil) do
    options = options!(environment)

    options =
      if dashboard do
        {children, plug} =
          dashboard.(%{
            instance: options[:instance][:name],
            users: environment["LOOM_USERS_FILE"],
            environment: environment
          })

        options
        |> Keyword.update!(:children, &(&1 ++ children))
        |> put_in([:server, :browser], plug)
      else
        options
      end

    Loom.Server.Host.start_link(options)
  end

  @doc "Says in a sentence why `start_link/1` returned `{:error, reason}`."
  def explain(reason, environment \\ System.get_env()) do
    database =
      "#{environment["LOOM_PG_DATABASE"]} at #{environment["LOOM_PG_HOST"]}:#{environment["LOOM_PG_PORT"] || 5432}"

    cond do
      mentions?(reason, [:postgres_host_not_private]) ->
        "LOOM_PG_TLS=off connects only to a private address, and #{environment["LOOM_PG_HOST"]} resolves to a public one; use LOOM_PG_TLS=verify"

      mentions?(reason, [:postgres_unavailable, :pool_unavailable, :pool_timeout]) ->
        "cannot open the database #{database} as #{environment["LOOM_PG_USERNAME"]}; check the address, the password and LOOM_PG_TLS"

      mentions?(reason, [:schema_unavailable, :incompatible_schema]) ->
        "the database #{database} is not prepared for this version of Loom; run the migration first"

      mentions?(reason, [:instance_owned]) ->
        "another server is running instance #{environment["LOOM_INSTANCE_ID"] || "loom"} on the database #{database}"

      refused = find(reason, :workflows_refused) ->
        "the workflows folder cannot be deployed: " <> refused

      mentions?(reason, [:eaddrinuse]) ->
        "port #{environment["LOOM_HTTP_PORT"] || 4117} is in use"

      true ->
        inspect(reason)
    end
  end

  defp find({tag, value}, tag) when is_binary(value), do: value
  defp find(term, tag) when is_tuple(term), do: find(Tuple.to_list(term), tag)
  defp find([head | tail], tag), do: find(head, tag) || find(tail, tag)
  defp find(_, _), do: nil

  defp mentions?(term, atoms) when is_atom(term), do: term in atoms
  defp mentions?(term, atoms) when is_tuple(term), do: mentions?(Tuple.to_list(term), atoms)
  defp mentions?([head | tail], atoms), do: mentions?(head, atoms) or mentions?(tail, atoms)
  defp mentions?(_, _), do: false

  @doc "The `Loom.Server.Host` options `environment` describes; raises an `ArgumentError` naming what is wrong."
  def options!(environment \\ System.get_env()) do
    directory = fetch!(environment, "LOOM_WORKFLOWS")
    {settings, instance} = Loom.Server.Folder.server!(directory)
    files = token_files!(environment)
    users = users!(environment, files)

    [
      pool_name: Loom.Server.Service.Pool,
      postgres: runtime!(environment),
      instance:
        Keyword.merge(instance,
          id: Map.get(environment, "LOOM_INSTANCE_ID", "loom"),
          name: Loom.Server.Service.Instance,
          service_resources: %{
            module: Loom.Server.Service.Resources,
            options: %{
              instance: Loom.Server.Service.Instance,
              application_name: text!(environment, "LOOM_APPLICATION_NAME", "Loom"),
              environment: text!(environment, "LOOM_ENVIRONMENT", "default")
            }
          },
          executor_inventory: Loom.Server.SeenWorkers.inventory(Loom.Server.Service.Instance),
          authorization: %{module: Policy, options: %{scope: @scope}}
        ) ++ archive!(environment),
      children:
        [
          {Loom.Server.SeenWorkers,
           instance: Loom.Server.Service.Instance, context: context("viewer")},
          %{id: :limits, start: {__MODULE__, :raise_limits, [Loom.Server.Service.Instance]}}
        ] ++ retention!(environment),
      folder: [directory: directory, settings: settings, context: context("folder")],
      server: [
        workflows: %{},
        deployments: true,
        authenticate: &authenticate(&1, files, users),
        http: [
          ip: ip!(environment),
          port: integer!(environment, "LOOM_HTTP_PORT", 4117, 0..65_535)
        ]
      ]
    ]
  end

  # The engine's default, 10,000 kept runs, suits a host that archives them. A server
  # must not stop taking runs one day: it keeps as many as the engine can, until an
  # operator sets a limit (`policy_set`, docs/storage-lifecycle.md).
  @kept_runs 1_000_000

  @doc false
  def raise_limits(instance) do
    context = context("operator", "loom")

    result =
      with {:ok, %{revision: 0} = policy} <- Loom.Lifecycle.policy_get(instance, context, %{}) do
        Loom.Lifecycle.policy_set(
          instance,
          context,
          policy
          |> Map.take([:min_age_ms, :max_history_rows, :max_lifecycle_rows])
          |> Map.merge(%{
            command_id: "loom-server-limits",
            expected_revision: 0,
            max_workflows: @kept_runs,
            max_hot_workflows: @kept_runs
          })
        )
      end

    with {:error, reason} <- result do
      require Logger
      Logger.error("The limit of kept runs could not be raised: #{inspect(reason)}")
    end

    :ignore
  end

  @doc """
  Create or upgrade the schema with the administrative role, and grant the runtime
  role what it needs. Stop every server of the older version first.
  """
  def migrate!(environment \\ System.get_env()) do
    {:ok, _} = Application.ensure_all_started(:loom_elixir)
    runtime = runtime!(environment)

    admin =
      Map.merge(runtime, %{
        username: fetch!(environment, "LOOM_PG_ADMIN_USERNAME"),
        password: password!(environment, "LOOM_PG_ADMIN_PASSWORD")
      })

    with {:ok, %{schema_version: version}} <- Loom.Postgres.migrate(admin),
         :ok <- Loom.Postgres.grant_runtime(admin, runtime.username) do
      {:ok, version}
    else
      error -> raise "the database could not be prepared: #{inspect(error)}"
    end
  end

  @doc false
  def context(kind, name \\ nil),
    do: %{schema_version: 1, scope: @scope, actor: %{id: name || kind, authority_ref: kind}}

  defp authenticate(token, files, users) do
    with :error <- token_kind(token, files),
         {:ok, user} <- Loom.Server.Users.authenticate(users, token) do
      {:ok,
       %{
         context: context(user.kind, user.name),
         roles: @roles[user.kind],
         workflows: :all
       }}
    end
  end

  defp token_kind(token, files) do
    Enum.find_value(files, :error, fn {kind, file} ->
      with {:ok, tokens} <- tokens(file),
           true <- Enum.reduce(tokens, false, &(Plug.Crypto.secure_compare(&1, token) or &2)) do
        {:ok, %{context: context(kind), roles: @roles[kind], workflows: :all}}
      else
        _ -> nil
      end
    end)
  end

  defp token_files!(environment) do
    files =
      for {kind, variable} <- @token_variables,
          kind != "operator" or Map.has_key?(environment, variable),
          do: {kind, fetch!(environment, variable)}

    tokens =
      Enum.flat_map(files, fn {kind, file} ->
        case tokens(file) do
          {:ok, tokens} ->
            tokens

          {:error, problem} ->
            raise ArgumentError, "#{@token_variables[kind]}: #{file} #{problem}"
        end
      end)

    if Enum.uniq(tokens) != tokens,
      do: raise(ArgumentError, "the token files share a token; give each its own")

    files
  end

  # Read again for every request as well. Mistakes are named here, at the start.
  defp users!(%{"LOOM_USERS_FILE" => file}, files) do
    case Loom.Server.Users.read(file) do
      {:ok, users, []} ->
        taken = Enum.flat_map(files, fn {_, file} -> elem(tokens(file), 1) end)

        if Enum.any?(users, &(&1.token in taken)),
          do: raise(ArgumentError, "the token files share a token; give each its own")

        file

      {:ok, _, problems} ->
        raise ArgumentError, "LOOM_USERS_FILE: #{file} #{Enum.join(problems, "; ")}"

      {:error, problem} ->
        raise ArgumentError, "LOOM_USERS_FILE: #{file} #{problem}"
    end
  end

  defp users!(_, _), do: nil

  # Deletes finished runs older than LOOM_RETENTION_DAYS (Loom.Server.Retention),
  # archiving each first when LOOM_ARCHIVE_DIR is set.
  defp retention!(environment) do
    case Map.get(environment, "LOOM_RETENTION_DAYS", "") do
      "" ->
        []

      _ ->
        [
          {Loom.Server.Retention,
           instance: Loom.Server.Service.Instance,
           context: context("operator", "retention"),
           days: integer!(environment, "LOOM_RETENTION_DAYS", nil, 1..3650),
           archive: Map.get(environment, "LOOM_ARCHIVE_DIR", "") != ""}
        ]
    end
  end

  defp archive!(environment) do
    case Map.get(environment, "LOOM_ARCHIVE_DIR", "") do
      "" ->
        []

      directory ->
        probe = Path.join(directory, ".loom-#{System.unique_integer([:positive])}")

        with true <- Path.type(directory) == :absolute,
             :ok <- File.write(probe, ""),
             :ok <- File.rm(probe) do
          [archive: %{module: :loom_archive_files, options: %{directory: directory}}]
        else
          _ ->
            raise ArgumentError,
                  "LOOM_ARCHIVE_DIR must be the absolute path of a directory the server can write to"
        end
    end
  end

  # One token per line. The file is read again for every request.
  defp tokens(file) do
    with {:ok, content} <- File.read(file),
         [_ | _] = tokens <- String.split(content, ~r/\s*\n\s*|\A\s+|\s+\z/, trim: true),
         true <-
           length(tokens) <= @max_tokens and Enum.all?(tokens, &(&1 =~ ~r/\A[!-~]{32,4096}\z/)) do
      {:ok, tokens}
    else
      {:error, reason} ->
        {:error, "cannot be read (#{:file.format_error(reason)})"}

      _ ->
        {:error, "must hold one to #{@max_tokens} tokens of at least 32 characters, one per line"}
    end
  end

  defp runtime!(environment) do
    config = %{
      host: fetch!(environment, "LOOM_PG_HOST"),
      port: integer!(environment, "LOOM_PG_PORT", 5432, 1..65_535),
      database: fetch!(environment, "LOOM_PG_DATABASE"),
      username: fetch!(environment, "LOOM_PG_USERNAME"),
      password: password!(environment, "LOOM_PG_PASSWORD"),
      pool_size: integer!(environment, "LOOM_PG_POOL_SIZE", 8, 1..64),
      tls:
        case Map.get(environment, "LOOM_PG_TLS", "verify") do
          "verify" -> :verify
          "local" -> :local
          "off" -> :off
          _ -> raise ArgumentError, "LOOM_PG_TLS must be verify, local or off"
        end
    }

    config =
      case environment do
        %{"LOOM_PG_CA_FILE" => file} -> Map.put(config, :cacertfile, file)
        _ -> config
      end

    unless Loom.Postgres.valid_config?(config),
      do:
        raise(
          ArgumentError,
          "the LOOM_PG_ settings are not valid: LOOM_PG_TLS=local needs LOOM_PG_HOST " <>
            "127.0.0.1 or ::1, LOOM_PG_TLS=off a private address or a name, and " <>
            "LOOM_PG_CA_FILE needs LOOM_PG_TLS=verify and an existing file"
        )

    if config.tls == :off do
      require Logger

      Logger.warning(
        "LOOM_PG_TLS=off: the database connection to #{config.host} is not encrypted; " <>
          "Loom connects only while every address of the host is private"
      )
    end

    config
  end

  # A function, so the password is read when a connection opens and never printed.
  defp password!(environment, variable) do
    read =
      case environment do
        %{^variable => value} -> fn -> value end
        _ -> password_file(fetch!(environment, variable <> "_FILE"), variable <> "_FILE")
      end

    if read.() == "", do: raise(ArgumentError, "#{variable} is empty")
    read
  end

  defp password_file(file, variable) do
    fn ->
      case File.read(file) do
        {:ok, content} ->
          String.trim_trailing(content, "\n")

        {:error, reason} ->
          raise ArgumentError,
                "#{variable}: #{file} cannot be read (#{:file.format_error(reason)})"
      end
    end
  end

  defp text!(environment, variable, default) do
    case Map.get(environment, variable, "") do
      "" ->
        default

      value when byte_size(value) <= 256 ->
        if String.valid?(value),
          do: value,
          else: raise(ArgumentError, "#{variable} must be UTF-8 text")

      _ ->
        raise ArgumentError, "#{variable} must be at most 256 bytes"
    end
  end

  defp ip!(environment) do
    address = Map.get(environment, "LOOM_HTTP_IP", "127.0.0.1")

    case :inet.parse_strict_address(String.to_charlist(address)) do
      {:ok, ip} -> ip
      _ -> raise ArgumentError, "LOOM_HTTP_IP must be an IP address"
    end
  end

  defp integer!(environment, variable, default, range) do
    case Integer.parse(Map.get(environment, variable, "#{default}")) do
      {n, ""} when is_integer(n) ->
        if n in range, do: n, else: integer!(variable, range)

      _ ->
        integer!(variable, range)
    end
  end

  defp integer!(variable, first..last//_),
    do: raise(ArgumentError, "#{variable} must be #{first} to #{last}")

  defp fetch!(environment, variable) do
    case Map.get(environment, variable) do
      value when value in [nil, ""] -> raise ArgumentError, "#{variable} is not set"
      value -> value
    end
  end
end
