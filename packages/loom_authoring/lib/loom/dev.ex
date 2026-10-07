defmodule Loom.Dev do
  @moduledoc "Minimal scriptable AF1 development surface. Remote actions use Loom.Client only."
  alias Loom.Authoring

  def execute(args) do
    {opts, args, invalid} =
      OptionParser.parse(args,
        strict: [
          remote: :boolean,
          limit: :integer,
          cursor: :string,
          input: :string,
          command_id: :string,
          host_run_id: :string,
          step: :string,
          attempt: :string
        ]
      )

    if invalid != [], do: raise(ArgumentError, "Unknown or malformed option")
    dispatch(args, opts)
  rescue
    e in [CompileError, SyntaxError, TokenMissingError] ->
      {:error,
       %{
         schema_version: 1,
         error: %{
           code: "operation_compile_failed",
           line: Map.get(e, :line),
           message: "Correct operation.ex before running fixtures."
         }
       }}

    e in [ArgumentError, File.Error, Jason.DecodeError, MatchError, KeyError, System.EnvError] ->
      # Avoid echoing paths, file bodies, credential errors or arbitrary exceptions.
      {:error,
       %{
         schema_version: 1,
         error: %{code: "development_command_failed", type: inspect(e.__struct__)}
       }}
  catch
    {:development_error, code, message} ->
      {:error, %{schema_version: 1, error: %{code: code, message: message}}}
  end

  defp fail(code, message), do: throw({:development_error, code, message})

  defp dispatch(["schema"], _),
    do: {:ok, %{capabilities: Authoring.capabilities(), definition: Authoring.schema()}}

  defp dispatch(["discover"], opts) do
    if opts[:remote],
      do: Loom.Client.authoring_catalogue(client(), Keyword.take(opts, [:limit, :cursor])),
      else:
        {:ok, %{schema_version: 1, profile: "fixed-v1", entries: contracts(), has_more: false}}
  end

  defp dispatch(["scaffold", profile, directory], _) when profile in ["coding", "document"] do
    directory = path(directory)
    if File.exists?(directory), do: fail("destination_exists", "Choose a new scaffold directory.")
    template = Path.join([:code.priv_dir(:loom_authoring), "templates", profile])
    File.mkdir_p!(Path.dirname(directory))
    File.cp_r!(template, directory)
    source = Path.join(:code.priv_dir(:authoring_worker), "operation.ex") |> File.read!()

    File.write!(
      Path.join(directory, "operation.ex"),
      String.replace(source, "AuthoringWorker.Operation", "WorkflowOperation")
    )

    File.write!(
      Path.join(directory, "README.md"),
      "# Loom development workflow\n\nEdit workflow.json and operation.ex; validate and test with loom_dev.py.\nThe operation module is trusted local code, executed only by the test command.\nRegistration exports JSON only. Custom worker code needs a reviewed worker rebuild.\nSee docs/authoring.md in Loom for commands, versioning and recovery.\n"
    )

    {:ok, %{schema_version: 1, directory: directory, profile: profile}}
  end

  defp dispatch(["validate", file], opts) do
    source = read(file)

    if opts[:remote],
      do: Loom.Client.validate_definition(client(), Jason.decode!(source)),
      else: {:ok, Authoring.validate(source, contracts())}
  end

  defp dispatch(["test", file], _) do
    source = read(file)
    report = Authoring.validate(source, contracts())

    if report.valid do
      {:ok, definition} = Authoring.decode(source)
      directory = Path.dirname(path(file))
      Code.compile_file(Path.join(directory, "operation.ex"))
      input = json(Path.join(directory, "input.json"))
      fixture = json(Path.join(directory, "fixtures.json"))
      {:ok, Loom.Dev.Fixtures.run(definition, input, fixture, WorkflowOperation)}
    else
      {:ok, report}
    end
  end

  defp dispatch(["register", file, directory], _) do
    source = read(file)
    report = Authoring.validate(source, contracts())

    if report.valid do
      {:ok, definition} = Authoring.decode(source)
      {:ok, bytes} = Authoring.encode(definition)

      identity =
        :crypto.hash(:sha256, definition.name <> "\0" <> definition.definition_version)
        |> Base.encode16(case: :lower)

      directory = path(directory)
      File.mkdir_p!(directory)
      target = Path.join(directory, identity <> ".json")
      temporary = target <> "." <> Base.encode16(:crypto.strong_rand_bytes(8)) <> ".tmp"
      File.write!(temporary, bytes, [:exclusive, :sync])

      try do
        case File.ln(temporary, target) do
          :ok ->
            :ok

          {:error, :eexist} ->
            if File.read!(target) != bytes,
              do:
                fail(
                  "immutable_version_conflict",
                  "Choose a new definition_version for changed content."
                )

          {:error, reason} ->
            raise File.Error, reason: reason, action: "register definition"
        end
      after
        File.rm(temporary)
      end

      {:ok,
       %{
         schema_version: 1,
         registration: target,
         definition_digest: report.definition_digest,
         next: "Restart the trusted development host to load this definition."
       }}
    else
      {:ok, report}
    end
  end

  defp dispatch(["run", file], opts) do
    source = read(file)
    definition = Jason.decode!(source)
    command_id = Keyword.fetch!(opts, :command_id)
    host_run_id = Keyword.fetch!(opts, :host_run_id)
    input = json(opts[:input] || Path.join(Path.dirname(file), "input.json"))
    c = client()

    with {:ok, %{"valid" => true} = report} <- Loom.Client.validate_definition(c, definition),
         {:ok, rows} <- all_rows(c, "", [], 0),
         true <-
           Enum.any?(
             rows,
             &(&1["kind"] == "workflow" and &1["name"] == definition["name"] and
                 &1["version"] == definition["definition_version"] and
                 &1["definition_digest"] == report["definition_digest"])
           ) do
      Loom.Client.submit(c, %{
        "command_id" => command_id,
        "host_run_id" => host_run_id,
        "workflow" => definition["name"],
        "version" => definition["definition_version"],
        "input" => input,
        "expected_definition_digest" => report["definition_digest"]
      })
    else
      {:ok, report} -> {:ok, report}
      {:error, _} = error -> error
      false -> {:error, %{schema_version: 1, error: %{code: "registered_definition_mismatch"}}}
    end
  end

  defp dispatch(["inspect", id], opts) do
    case {opts[:step], opts[:attempt]} do
      {nil, nil} ->
        Loom.Client.get(client(), id)

      {step, attempt} when is_binary(step) and is_binary(attempt) ->
        Loom.Client.attempt(client(), id, step, attempt)

      _ ->
        fail("incomplete_attempt_identity", "Supply both --step and --attempt.")
    end
  end

  defp dispatch(["diff", before, after_file], _) do
    {:ok, left} = Authoring.decode(read(before))
    {:ok, right} = Authoring.decode(read(after_file))
    {:ok, a} = Authoring.encode(left)
    {:ok, b} = Authoring.encode(right)

    {:ok,
     %{
       schema_version: 1,
       changed: a != b,
       immutable_version_conflict:
         a != b and left.name == right.name and
           left.definition_version == right.definition_version,
       before: Jason.decode!(a),
       after: Jason.decode!(b)
     }}
  end

  defp dispatch(_, _),
    do:
      {:error,
       %{
         schema_version: 1,
         error: %{
           code: "usage",
           commands: [
             "schema",
             "discover [--remote]",
             "scaffold coding|document DIRECTORY",
             "validate WORKFLOW [--remote]",
             "test WORKFLOW",
             "register WORKFLOW DIRECTORY",
             "run WORKFLOW --command-id ID --host-run-id ID",
             "inspect RUN [--step STEP --attempt ATTEMPT]",
             "diff BEFORE AFTER"
           ]
         }
       }}

  def contracts,
    do:
      Enum.map(Enum.sort(AuthoringWorker.Contracts.all()), fn {{name, version}, schema} ->
        Map.merge(schema, %{
          "operation" => name,
          "version" => version,
          "effect" => "idempotent_mutation",
          "dispatch" => "remote"
        })
      end)

  defp client do
    token = System.fetch_env!("LOOM_TOKEN_FILE") |> File.read!() |> String.trim()
    %{url: System.get_env("LOOM_URL", "http://127.0.0.1:4117"), token: token}
  end

  defp all_rows(_, _, _, n) when n > 26, do: {:error, %{error: %{code: "catalogue_limit"}}}

  defp all_rows(c, cursor, rows, n) do
    with {:ok, page} <- Loom.Client.authoring_catalogue(c, cursor: cursor, limit: 20) do
      if page["has_more"],
        do: all_rows(c, page["next_cursor"], rows ++ page["entries"], n + 1),
        else: {:ok, rows ++ page["entries"]}
    end
  end

  defp path(file), do: Path.expand(file, System.get_env("LOOM_DEV_CWD", File.cwd!()))

  defp read(file) do
    file = path(file)
    if File.stat!(file).size > 131_072, do: raise(ArgumentError, "File too large")
    File.read!(file)
  end

  defp json(file), do: file |> read() |> Jason.decode!()
end
