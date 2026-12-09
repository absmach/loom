# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.Folder do
  @moduledoc """
  A folder of workflows, as the development server (`mix loom.serve`), the durable
  server (`Loom.Server.Service`) and the Compose stack serve it.

  Every `*.json` file except `operations.json` is a workflow-v1 definition (the
  format `mix loom.dev` validates), served under its `name` and `definition_version`.
  Each operation the definitions name is registered for remote workers (Python,
  JavaScript, Go) as a journaled operation, so workers record their model and tool
  calls one by one.

  The optional `operations.json` sets what differs from the defaults. A key with an
  `@` is an operation:

      {
        "agent.research@1": {"effect": "billable", "lease_ms": 120000,
                             "recovery": {"billable": "suspend"}},
        "http.billing@1": {"http": {"base_url": "https://billing.example.com",
          "allow": [["POST", "/v1/charges"]], "idempotency_header": "Idempotency-Key",
          "headers": {"authorization": {"env": "BILLING_TOKEN", "prefix": "Bearer "}}}},
        "rate_limits": {"model-tokens": {"limit": 100000, "period_ms": 60000}},
        "circuit_breakers": {"model": {"failure_threshold": 5, "open_ms": 30000}},
        "lease_ms": 30000,
        "restart_recovery": "automatic"
      }

  Per operation:

  - `effect`: `read_only`, `billable`, `idempotent_mutation` (default) or
    `uncertain_mutation`.
  - `lease_ms` (3,000–600,000): how long a worker that went silent keeps this
    operation's step before another worker gets it.
  - `recovery`: what a replacement does with a call the lost worker left open:
    `billable` (`retry` or `suspend`), `uncertain` (`reconcile` or `suspend`) and
    `on_unresolved` (`surface`, `fail` or `suspend`).
  - `automatic_retry`: `true` lets a step's `retry` policy repeat a failed `billable`
    operation.
  - `journaled`: `false` for an operation whose effects do not go through `step`; a
    lost worker then suspends the run.
  - `description`, `input_schema`, `output_schema`: what it does, takes and returns,
    for whoever writes workflows, a person or an agent. A workflow can be checked
    against them before it is deployed. No run depends on them, so they may change.
  - `http`: instead of the settings above (not the descriptions), a built-in HTTP destination (`Loom.HTTP`) the
    server calls itself.

  For the whole server:

  - `rate_limits` (`limit`, `period_ms`, `partition`, `max_keys`) and
    `circuit_breakers` (`failure_threshold`, `window_ms`, `open_ms`, `max_open_ms`,
    `probes`, `probe_timeout_ms`, `when_open`), by name.
  - `lease_ms` (default 30,000): the lease of operations that set none.
  - `max_outstanding` (1–1,024, default 256): remote steps offered or running at once.
    Further steps wait, those of higher priority and of older runs first. A run that
    another run waits for may exceed it.
  - `restart_recovery`: after the server restarts, `automatic` (default) resumes the
    runs that can resume safely; `explicit` suspends every active run for a person.

  An unknown setting or a value out of range raises an `ArgumentError` that names it.
  """

  @effects ~w(read_only billable idempotent_mutation uncertain_mutation)
  @recovery %{
    "billable" => ~w(retry suspend),
    "uncertain" => ~w(suspend reconcile),
    "on_unresolved" => ~w(suspend fail surface)
  }
  @rate_limit %{
    "limit" => :integer,
    "period_ms" => :integer,
    "partition" => ~w(instance tenant),
    "max_keys" => :integer
  }
  @circuit_breaker %{
    "failure_threshold" => :integer,
    "window_ms" => :integer,
    "open_ms" => :integer,
    "max_open_ms" => :integer,
    "probes" => :integer,
    "probe_timeout_ms" => :integer,
    "when_open" => ~w(wait fail)
  }

  defmodule NeverExecute do
    @moduledoc false
    def execute(_, _), do: raise("a remote operation was executed locally")
  end

  @doc """
  The folder as a map:

  - `workflows`: the definitions by name and version
  - `configured`: the operations `operations.json` sets, for `Loom.Deployments`
  - `settings`: what `operations.json` sets for the whole server, as written
  - `instance`: the `Loom` options of a host that serves the folder as it is now:
    every operation, and `rate_limits`, `circuit_breakers`, `remote` and
    `restart_recovery` when set

  `empty: true` accepts a folder without definitions.
  """
  def load!(directory, options \\ []) do
    workflows = workflows!(directory, Keyword.get(options, :empty, false))
    {operations, settings} = settings!(directory)

    %{
      workflows: workflows,
      configured: configured(operations),
      settings: settings,
      instance: [operations: operations(workflows, operations)] ++ instance(settings)
    }
  end

  @doc """
  Only what `operations.json` sets for the whole server: `{settings, options}`, as
  written and as `Loom` options.
  """
  def server!(directory) do
    directory!(directory)
    {_, settings} = settings!(directory)
    {settings, instance(settings)}
  end

  @doc "How an operation runs that a definition names and nothing configures."
  def default, do: remote("default", %{})

  defp workflows!(directory, empty) do
    directory!(directory)

    files =
      Enum.sort(Path.wildcard(Path.join(directory, "*.json"))) --
        [Path.join(directory, "operations.json")]

    if files == [] and not empty,
      do: raise(ArgumentError, "no workflow definitions (*.json) in #{directory}")

    Enum.reduce(files, %{}, fn file, acc ->
      definition =
        case Loom.Authoring.decode(File.read!(file)) do
          {:ok, definition} ->
            definition

          {:error, diagnostics} ->
            raise ArgumentError,
                  "#{Path.basename(file)} is not a valid definition: #{inspect(diagnostics)}"
        end

      key = {definition.name, definition.definition_version}

      if Map.has_key?(acc, key),
        do:
          raise(
            ArgumentError,
            "#{Path.basename(file)}: another file already defines " <>
              "#{definition.name} version #{definition.definition_version}"
          )

      Map.put(acc, key, definition)
    end)
  end

  defp directory!(directory) do
    unless File.dir?(directory), do: raise(ArgumentError, "no workflows folder at #{directory}")
  end

  defp settings!(directory) do
    with {:ok, json} <- File.read(Path.join(directory, "operations.json")),
         {:ok, settings} when is_map(settings) <- Jason.decode(json) do
      Map.split_with(settings, fn {key, _} -> key =~ "@" end)
    else
      {:error, :enoent} -> {%{}, %{}}
      {:ok, _} -> invalid("the file", "must hold a JSON object")
      {:error, %Jason.DecodeError{} = e} -> invalid("the file", Exception.message(e))
      {:error, reason} -> invalid("the file", "cannot be read (#{inspect(reason)})")
    end
  end

  @doc """
  The registration of every operation the definitions name or `settings` (the
  operation entries of `operations.json`) configures.
  """
  def operations(workflows, settings \\ %{}) do
    named =
      for {_, definition} <- workflows,
          operation <- Loom.Deployments.operations(definition),
          into: %{},
          do: {operation, default()}

    # An undo a worker registers with a call is named by no definition.
    Map.merge(named, configured(settings))
  end

  @doc "The registrations of the operation entries of `operations.json` (`\"name@version\"`)."
  def configured(settings) do
    Map.new(settings, fn {key, full} ->
      operation =
        case Regex.run(~r/\A(.+)@([^@]+)\z/, key) do
          [_, name, version] -> {name, version}
          _ -> invalid(key, "is not an operation (name@version)")
        end

      if not is_map(full), do: invalid(key, "must be an object")
      {contract, entry} = Map.split(full, ~w(description input_schema output_schema))

      registration =
        case entry do
          %{"http" => http} when map_size(entry) == 1 -> http(key, http)
          %{"http" => _} -> invalid(key, "takes no other setting next to http")
          _ -> remote(key, entry)
        end

      {operation, contract(key, contract, registration)}
    end)
  end

  defp contract(_, contract, registration) when contract == %{}, do: registration

  defp contract(key, contract, registration) do
    for {field, value} <- contract do
      cond do
        field == "description" ->
          if not (is_binary(value) and byte_size(value) <= 512),
            do: invalid("#{key}: description", "must be a text of at most 512 bytes")

        not Loom.Authoring.Schema.valid_contract?(value) ->
          invalid(
            "#{key}: #{field}",
            "must be a JSON Schema that uses only type, properties, required, " <>
              "additionalProperties, items, enum, minLength, maxLength, minimum, maximum and maxItems"
          )

        true ->
          :ok
      end
    end

    if byte_size(Jason.encode!(contract)) > 8192,
      do: invalid(key, "has descriptions of more than 8,192 bytes")

    Map.put(registration, :contract, contract)
  end

  defp remote(key, entry) do
    base = %{
      module: NeverExecute,
      options: %{},
      effect: :idempotent_mutation,
      dispatch: :remote,
      journaled: true
    }

    operation =
      Enum.reduce(entry, base, fn
        {"effect", value}, acc ->
          Map.put(acc, :effect, choice("#{key}: effect", value, @effects))

        {"lease_ms", value}, acc ->
          Map.put(acc, :lease_ms, lease("#{key}: lease_ms", value))

        {"recovery", %{} = policy}, acc ->
          Map.put(acc, :recovery, fields("#{key}: recovery", policy, @recovery))

        {"automatic_retry", value}, acc when is_boolean(value) ->
          Map.put(acc, :automatic_retry, value)

        {"journaled", value}, acc when is_boolean(value) ->
          Map.put(acc, :journaled, value)

        {field, _}, _ when field in ~w(recovery automatic_retry journaled) ->
          invalid("#{key}: #{field}", "has the wrong type")

        {field, _}, _ ->
          invalid("#{key}: #{field}", "is not a setting")
      end)

    if operation.effect == :uncertain_mutation and operation[:automatic_retry],
      do: invalid("#{key}: automatic_retry", "is not possible for an uncertain_mutation")

    if not operation.journaled and Map.has_key?(operation, :recovery),
      do: invalid("#{key}: recovery", "needs a journaled operation")

    operation
  end

  # A built-in HTTP destination (Loom.HTTP), run by the server itself.
  @http_keys %{
    "base_url" => :base_url,
    "allow" => :allow,
    "headers" => :headers,
    "idempotency_header" => :idempotency_header,
    "effect" => :effect,
    "timeout_ms" => :timeout_ms,
    "max_response_bytes" => :max_response_bytes,
    "response_headers" => :response_headers,
    "allow_http" => :allow_http
  }
  defp http(key, %{"base_url" => _, "allow" => allow} = spec) do
    unknown = Map.keys(spec) -- Map.keys(@http_keys)
    if unknown != [], do: invalid(key, "has unknown http options: #{inspect(unknown)}")

    options =
      Enum.map(spec, fn
        {"allow", _} -> {:allow, Enum.map(allow, fn [m, p] -> {m, p} end)}
        {"headers", h} -> {:headers, Map.new(h, fn {k, v} -> {k, header(v)} end)}
        {"effect", e} -> {:effect, choice("#{key}: effect", e, @effects)}
        {option, value} -> {Map.fetch!(@http_keys, option), value}
      end)

    Loom.HTTP.operation(options)
  end

  defp http(key, _), do: invalid("#{key}: http", "needs base_url and allow")

  defp header(%{"env" => var} = h), do: {:env, var, Map.get(h, "prefix", "")}
  defp header(value) when is_binary(value), do: value

  defp instance(settings) do
    {remote, settings} = Map.split(settings, ~w(lease_ms max_outstanding))

    remote =
      Map.new(remote, fn
        {"lease_ms", value} -> {:lease_ms, lease("lease_ms", value)}
        {"max_outstanding", n} when is_integer(n) and n in 1..1024 -> {:max_outstanding, n}
        {"max_outstanding", _} -> invalid("max_outstanding", "must be 1 to 1024")
      end)

    options =
      Enum.map(settings, fn
        {"rate_limits", value} ->
          {:rate_limits,
           named!("rate_limits", value, @rate_limit, &Loom.Instance.valid_rate_limits?/1)}

        {"circuit_breakers", value} ->
          {:circuit_breakers,
           named!(
             "circuit_breakers",
             value,
             @circuit_breaker,
             &Loom.Instance.valid_circuit_breakers?/1
           )}

        {"restart_recovery", value} ->
          {:restart_recovery, choice("restart_recovery", value, ~w(automatic explicit))}

        {key, _} ->
          invalid(key, "is not a setting (an operation is written name@version)")
      end)

    # A server queues what it cannot offer yet; an embedded engine refuses it by default.
    [remote: Map.put_new(remote, :max_outstanding, 256), capacity: %{when_full: :wait}] ++ options
  end

  # Named limiters or breakers: each entry is checked alone, so the error names it.
  defp named!(setting, %{} = entries, known, valid?) do
    configured =
      Map.new(entries, fn {name, entry} ->
        path = "#{setting}.#{name}"

        entry =
          if is_map(entry),
            do: fields(path, entry, known),
            else: invalid(path, "must be an object")

        if not valid?.(%{name => entry}), do: invalid(path, "has a missing or out-of-range value")
        {name, entry}
      end)

    if valid?.(configured), do: configured, else: invalid(setting, "has too many entries")
  end

  defp named!(setting, _, _, _), do: invalid(setting, "must be an object")

  defp fields(path, entry, known) do
    Map.new(entry, fn {field, value} ->
      value =
        case Map.get(known, field) do
          nil -> invalid("#{path}.#{field}", "is not a setting")
          :integer when is_integer(value) -> value
          :integer -> invalid("#{path}.#{field}", "must be a whole number")
          choices -> choice("#{path}.#{field}", value, choices)
        end

      # One of this module's own names, so the atoms are bounded.
      {String.to_atom(field), value}
    end)
  end

  defp choice(path, value, choices) do
    if value in choices,
      do: String.to_atom(value),
      else: invalid(path, "must be one of #{Enum.join(choices, ", ")}")
  end

  defp lease(_, value) when is_integer(value) and value in 3_000..600_000, do: value
  defp lease(path, _), do: invalid(path, "must be 3000 to 600000")

  defp invalid(what, problem), do: raise(ArgumentError, "operations.json: #{what} #{problem}")
end
