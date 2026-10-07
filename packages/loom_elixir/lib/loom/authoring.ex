defmodule Loom.Authoring do
  @moduledoc """
  Fixed-workflow authoring v1. JSON decoding and structural schemas share the
  native definition descriptors; native validation remains authoritative.
  Diagnostic paths are JSON Pointers (array indices are zero-based).
  Validation does not grant permission, register code or execute operations.
  """
  alias Loom.Authoring.Schema
  @max_bytes 131_072

  def capabilities do
    %{
      schema_version: 1,
      profile: "fixed-v1",
      step_kinds: ["operation", "gate"],
      unsupported: ["loop", "wait", "child"],
      max_bytes: @max_bytes,
      max_diagnostics: 32,
      authorization: "validation_is_not_authorization"
    }
  end

  def catalogue(instance, context), do: :loom_authoring.catalogue(instance, context)

  def visible_workflow?(instance, context, definition),
    do: :loom_authoring.workflow(instance, context, definition) == :ok

  def schema do
    Schema.project(:loom_protocol.definition_descriptor())
    |> Map.put("$schema", "https://json-schema.org/draft/2020-12/schema")
    |> Map.put("title", "Loom fixed workflow v1")
    |> Map.put("x-max-bytes", @max_bytes)
  end

  @doc "Decode bounded JSON text, or a JSON-keyed map, without interning atoms."
  def decode(bytes) when is_binary(bytes) and byte_size(bytes) <= @max_bytes do
    try do
      bytes |> :json.decode() |> decode_value()
    rescue
      _ -> {:error, [diagnostic(:invalid_json, [], "Provide valid UTF-8 JSON.")]}
    end
  end

  def decode(bytes) when is_binary(bytes),
    do: {:error, [diagnostic(:payload_limit_exceeded, [], "Limit definitions to 131072 bytes.")]}

  def decode(value), do: decode_value(value)

  defp decode_value(value) do
    with :ok <- bounded(value),
         {:ok, native} <- Schema.decode(:loom_protocol.definition_descriptor(), value, []) do
      case Loom.Workflow.validate(native) do
        {:ok, _} -> {:ok, native}
        {:error, error} -> {:error, native_diagnostics(error, native)}
      end
    end
  end

  @doc "Validate against a supplied public catalogue. An omitted catalogue checks structure only."
  def validate(source, catalogue \\ nil) do
    case decode(source) do
      {:ok, definition} ->
        diagnostics =
          if catalogue == nil, do: [], else: operation_diagnostics(definition, catalogue)

        {:ok, digest} = Loom.Workflow.digest(definition)

        report(diagnostics,
          definition_digest: digest,
          checks: if(catalogue == nil, do: "structure", else: "structure_and_catalogue")
        )

      {:error, diagnostics} ->
        report(diagnostics, checks: "structure")
    end
  end

  @doc "Deterministic native-v1 JSON; no whitespace, UTF-8 byte-sorted keys."
  def encode(definition) do
    with {:ok, _} <- Loom.Workflow.validate(definition) do
      {:ok, IO.iodata_to_binary(:json.encode(definition, &canonical/2))}
    end
  end

  defp canonical(map, encoder) when is_map(map) do
    map
    |> Enum.map(fn {key, value} -> {to_string(key), value} end)
    |> Enum.sort_by(&elem(&1, 0))
    |> :json.encode_key_value_list(encoder)
  end

  defp canonical(value, encoder), do: :json.encode_value(value, encoder)

  def report(diagnostics, fields \\ []) do
    Map.merge(Map.new(fields), %{
      schema_version: 1,
      profile: "fixed-v1",
      valid: diagnostics == [],
      diagnostics: Enum.take(diagnostics, 32),
      truncated: length(diagnostics) > 32
    })
  end

  def diagnostic(code, path, message) do
    %{
      code: to_string(code),
      path: pointer(path),
      message: message
    }
  end

  def pointer(path),
    do:
      Enum.map_join(
        path,
        "",
        &("/" <> (&1 |> to_string() |> String.replace("~", "~0") |> String.replace("/", "~1")))
      )

  # Bound arbitrary in-process JSON maps as well as HTTP/text inputs before decode.
  defp bounded(value) do
    try do
      walk(value, 0, {16_384, @max_bytes})
      if IO.iodata_length(:json.encode(value)) > @max_bytes, do: throw(:authoring_limit)
      :ok
    rescue
      _ -> {:error, [diagnostic(:invalid_json, [], "Use JSON values only.")]}
    catch
      :authoring_limit ->
        {:error, [diagnostic(:payload_limit_exceeded, [], "Reduce definition size or nesting.")]}

      :authoring_json ->
        {:error, [diagnostic(:invalid_json, [], "Use bounded JSON values and string keys.")]}
    end
  end

  defp walk(_, depth, {nodes, bytes}) when depth > 24 or nodes <= 0 or bytes < 0,
    do: throw(:authoring_limit)

  defp walk(value, _, {nodes, bytes}) when is_binary(value) do
    if byte_size(value) > bytes, do: throw(:authoring_limit)
    {nodes - 1, bytes - byte_size(value)}
  end

  defp walk(value, depth, {nodes, bytes}) when is_map(value) do
    Enum.reduce(value, {nodes - 1, bytes}, fn {key, item}, budget ->
      if not is_binary(key) or byte_size(key) > 256, do: throw(:authoring_json)
      walk(item, depth + 1, walk(key, depth + 1, budget))
    end)
  end

  defp walk(value, depth, {nodes, bytes}) when is_list(value),
    do: Enum.reduce(value, {nodes - 1, bytes}, &walk(&1, depth + 1, &2))

  defp walk(value, _, {nodes, bytes}) when is_number(value) or value in [nil, :null, true, false],
    do: {nodes - 1, bytes - 8}

  defp walk(_, _, _), do: throw(:authoring_json)

  defp native_diagnostics(%{reason: {:invalid_graph, _}}, definition) do
    steps = definition.steps
    ids = Enum.map(steps, & &1.id)

    errors =
      Enum.with_index(steps)
      |> Enum.flat_map(fn {step, index} ->
        duplicate =
          if Enum.count(ids, &(&1 == step.id)) > 1,
            do: [diagnostic(:duplicate_step, [:steps, index, :id], "Use a unique step ID.")],
            else: []

        missing =
          for {dep, position} <- Enum.with_index(step.dependencies),
              dep not in ids,
              do:
                diagnostic(
                  :unknown_dependency,
                  [:steps, index, :dependencies, position],
                  "Reference an existing step ID."
                )

        duplicate ++ missing
      end)

    if errors == [] do
      # This only explains a graph already rejected by the native validator.
      for {step, index} <- Enum.with_index(steps),
          cyclic?(step.id, step.dependencies, steps, MapSet.new()),
          do:
            diagnostic(
              :dependency_cycle,
              [:steps, index, :dependencies],
              "Remove the circular dependency."
            )
    else
      errors
    end
  end

  defp native_diagnostics(%{reason: reason, path: path}, definition) do
    path =
      case path do
        [:steps, id | rest] when is_binary(id) ->
          [:steps, Enum.find_index(definition.steps, &(&1.id == id)) | rest]

        _ ->
          path
      end

    code = if is_atom(reason), do: reason, else: :invalid_definition
    [diagnostic(code, path, "Correct the value at this source path; see the definition schema.")]
  end

  defp cyclic?(_, [], _, _), do: false
  defp cyclic?(target, [target | _], _, _), do: true

  defp cyclic?(target, [id | rest], steps, seen) do
    if MapSet.member?(seen, id) do
      cyclic?(target, rest, steps, seen)
    else
      step = Enum.find(steps, &(&1.id == id))
      cyclic?(target, step.dependencies ++ rest, steps, MapSet.put(seen, id))
    end
  end

  defp operation_diagnostics(definition, catalogue) do
    Enum.with_index(definition.steps)
    |> Enum.flat_map(fn
      {%{kind: :operation} = step, index} ->
        contract =
          Enum.find(
            catalogue,
            &(&1["operation"] == step.operation and &1["version"] == step.operation_version)
          )

        cond do
          contract != nil ->
            Schema.check_input(step.input, contract["input_schema"], [:steps, index, :input])

          Enum.any?(catalogue, &(&1["operation"] == step.operation)) ->
            [
              diagnostic(
                :incompatible_operation_version,
                [:steps, index, :operation_version],
                "Select a discoverable operation version."
              )
            ]

          true ->
            [
              diagnostic(
                :operation_unavailable,
                [:steps, index, :operation],
                "Operation is unknown or not visible in this catalogue."
              )
            ]
        end

      _ ->
        []
    end)
  end
end
