defmodule Loom.Server.Dev do
  @moduledoc """
  A local development server: one command, no database, no credentials to set up.

      cd packages/loom_server
      mix loom.serve --workflows ../../my-app/workflows --skip-time

  It starts a Loom instance on in-memory storage and the HTTP API, and serves
  every workflow-v1 definition (`*.json`, the format `mix loom.dev` validates) in
  the workflows directory under its `name` and `definition_version`. Each
  operation those definitions name is registered for remote workers (JavaScript,
  Python, Go) as a journaled operation; `operations.json` in the same directory
  may set an operation's effect, for example
  `{"agent.research@1": {"effect": "billable"}}` (default `idempotent_mutation`),
  or make it a built-in HTTP destination (`Loom.HTTP`) the server calls itself:
  `{"http.billing@1": {"http": {"base_url": "https://billing.example.com",
  "allow": [["POST", "/v1/charges"]], "headers": {"authorization": {"env":
  "BILLING_TOKEN", "prefix": "Bearer "}}, "idempotency_header": "Idempotency-Key"}}}`.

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
  @effects ~w(read_only billable idempotent_mutation uncertain_mutation)

  defmodule Policy do
    @moduledoc false
    def authorize(_, _, _, _), do: :allow
  end

  defmodule NeverExecute do
    @moduledoc false
    def execute(_, _), do: raise("a remote operation was executed locally")
  end

  @doc """
  The children to supervise: the instance, the HTTP listener and, with
  `skip_time: true`, automatic time skipping. Options: `:workflows` (directory),
  `:port` (default 7070), `:skip_time`, `:name` (instance name).
  """
  def children(options) do
    workflows = load!(Keyword.fetch!(options, :workflows))
    name = Keyword.get(options, :name, Loom.Server.Dev.Instance)
    Loom.Clock.virtual()

    [
      {Loom,
       id: "dev-#{System.unique_integer([:positive])}",
       name: name,
       storage: :ets,
       authorization: %{module: Policy, options: %{}},
       fault_injection: true,
       operations: operations(workflows, overrides(Keyword.fetch!(options, :workflows)))},
      {Loom.Server,
       instance: name,
       workflows: workflows,
       dev: true,
       http: [port: Keyword.get(options, :port, 7070)],
       authenticate: &authenticate(&1, Map.keys(workflows))}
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

  @doc "The workflow-v1 definitions in `directory`, keyed by `{name, version}`."
  def load!(directory) do
    files =
      Path.wildcard(Path.join(directory, "*.json")) -- [Path.join(directory, "operations.json")]

    if files == [], do: raise(ArgumentError, "no workflow definitions (*.json) in #{directory}")

    Map.new(files, fn file ->
      case Loom.Authoring.decode(File.read!(file)) do
        {:ok, definition} ->
          {{definition.name, definition.definition_version}, definition}

        {:error, diagnostics} ->
          raise ArgumentError,
                "#{Path.basename(file)} is not a valid definition: #{inspect(diagnostics)}"
      end
    end)
  end

  @doc "A remote, journaled registration for every operation the definitions name."
  def operations(workflows, overrides \\ %{}) do
    for {_, definition} <- workflows, {name, version} <- named(definition), into: %{} do
      case Map.get(overrides, "#{name}@#{version}", %{}) do
        %{"http" => http} -> {{name, version}, http(http)}
        override -> {{name, version}, remote(Map.get(override, "effect", "idempotent_mutation"))}
      end
    end
  end

  defp remote(effect) do
    true = effect in @effects

    %{
      module: NeverExecute,
      options: %{},
      effect: String.to_existing_atom(effect),
      dispatch: :remote,
      journaled: true
    }
  end

  # A built-in HTTP destination (Loom.HTTP), run by the server itself:
  # `{"base_url", "allow": [["POST", "/v1/x"]], "headers": {"name": "value" |
  # {"env": "VAR", "prefix": "Bearer "}}, "idempotency_header", "effect",
  # "timeout_ms", "max_response_bytes", "response_headers", "allow_http"}`.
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
  defp http(%{"base_url" => _, "allow" => allow} = spec) do
    unknown = Map.keys(spec) -- Map.keys(@http_keys)
    if unknown != [], do: raise(ArgumentError, "unknown http options: #{inspect(unknown)}")

    options =
      Enum.map(spec, fn
        {"allow", _} -> {:allow, Enum.map(allow, fn [m, p] -> {m, p} end)}
        {"headers", h} -> {:headers, Map.new(h, fn {k, v} -> {k, header(v)} end)}
        {"effect", e} when e in @effects -> {:effect, String.to_existing_atom(e)}
        {key, value} -> {Map.fetch!(@http_keys, key), value}
      end)

    Loom.HTTP.operation(options)
  end

  defp header(%{"env" => var} = h), do: {:env, var, Map.get(h, "prefix", "")}
  defp header(value) when is_binary(value), do: value

  defp overrides(directory) do
    path = Path.join(directory, "operations.json")
    if File.exists?(path), do: Jason.decode!(File.read!(path)), else: %{}
  end

  # Operation steps, loop phases, and the definitions of child, map and spawn steps.
  defp named(%{steps: steps}) do
    Enum.flat_map(steps, fn step ->
      own =
        case step do
          %{kind: :operation, operation: o, operation_version: v} ->
            [{o, v}]

          %{kind: :loop, generate: g, verify: v} ->
            [{g.operation, g.operation_version}, {v.operation, v.operation_version}]

          _ ->
            []
        end

      nested =
        [Map.get(step, :definition)] ++
          Enum.map(
            get_in(step, [Access.key(:spawn, %{}), Access.key(:definitions, [])]),
            & &1.definition
          )

      own ++ Enum.flat_map(Enum.reject(nested, &is_nil/1), &named/1)
    end)
    |> Enum.uniq()
  end

  defp authenticate("dev", workflows), do: {:ok, principal("dev", [:application], workflows)}

  defp authenticate("dev-worker", workflows),
    do: {:ok, principal("dev-worker", [:worker], workflows)}

  defp authenticate(_, _), do: :error

  defp principal(actor, roles, workflows),
    do: %{
      scope: @scope,
      context: %{schema_version: 1, scope: @scope, actor: %{id: actor, authority_ref: actor}},
      roles: roles,
      workflows: workflows
    }
end
