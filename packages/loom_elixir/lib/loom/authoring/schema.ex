# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Authoring.Schema do
  @moduledoc false
  alias Loom.Authoring, as: A

  def decode({:optional, kind}, value, path), do: decode(kind, value, path)

  def decode({:object, fields}, value, path) when is_map(value) do
    known = Map.new(fields, fn {key, kind} -> {Atom.to_string(key), {key, kind}} end)
    unknown = Map.keys(value) -- Map.keys(known)

    if unknown != [] do
      {:error,
       [
         A.diagnostic(
           :unknown_field,
           path ++ [hd(Enum.sort(unknown))],
           "Remove the unknown field."
         )
       ]}
    else
      Enum.reduce_while(Enum.sort(fields), {:ok, %{}}, fn {key, kind}, {:ok, acc} ->
        case Map.fetch(value, Atom.to_string(key)) do
          {:ok, raw} ->
            case decode(kind, raw, path ++ [key]) do
              {:ok, decoded} -> {:cont, {:ok, Map.put(acc, key, decoded)}}
              error -> {:halt, error}
            end

          :error ->
            if match?({:optional, _}, kind),
              do: {:cont, {:ok, acc}},
              else:
                {:halt,
                 {:error, [A.diagnostic(:required, path ++ [key], "Add this required field.")]}}
        end
      end)
    end
  end

  def decode({:object, _}, _, path), do: invalid(path)

  def decode({:list, kind, min, max}, values, path)
      when is_list(values) and length(values) >= min and length(values) <= max do
    Enum.with_index(values)
    |> Enum.reduce_while({:ok, []}, fn {value, i}, {:ok, acc} ->
      case decode(kind, value, path ++ [i]) do
        {:ok, decoded} -> {:cont, {:ok, [decoded | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, values} -> {:ok, Enum.reverse(values)}
      error -> error
    end
  end

  def decode({:list, _, _, _}, _, path), do: invalid(path)

  # A condition is a path and one operator, or an any_of / all_of group.
  def decode(:condition, value, path) when is_map(value) do
    if Map.has_key?(value, "any_of") or Map.has_key?(value, "all_of"),
      do: decode(:loom_protocol.group_descriptor(), value, path),
      else: decode(:loom_protocol.condition_descriptor(), value, path)
  end

  def decode(:condition, _, path), do: invalid(path)

  def decode(:run_if, value, path) when is_map(value) do
    {group, rest} = Map.split(value, ["any_of", "all_of"])
    {step, rest} = Map.split(rest, ["step"])

    with {:ok, decoded} <-
           decode(:condition, if(group == %{}, do: rest, else: Map.merge(group, rest)), path),
         {:ok, %{step: s}} <- decode({:object, [step: :id]}, step, path) do
      {:ok, Map.put(decoded, :step, s)}
    end
  end

  def decode(:run_if, _, path), do: invalid(path)

  def decode(:definition, value, path),
    do: decode(:loom_protocol.definition_descriptor(), value, path)

  def decode(:step, %{"kind" => kind} = value, path)
      when kind in ["operation", "gate", "loop", "wait", "sleep", "child", "map", "service"] do
    kind =
      Enum.find(
        [:operation, :gate, :loop, :wait, :sleep, :child, :map, :service],
        &(to_string(&1) == kind)
      )

    decode(:loom_protocol.step_descriptor(kind), value, path)
  end

  def decode(:step, _, path),
    do:
      {:error,
       [
         A.diagnostic(
           :unsupported_feature,
           path ++ [:kind],
           "workflow-v1 supports operation, gate, loop, wait, sleep, child and map steps."
         )
       ]}

  def decode({:enum, values}, value, path) do
    case Enum.find(values, &(to_string(&1) == value)) do
      nil -> invalid(path)
      native -> {:ok, native}
    end
  end

  # Placement labels: at most 16 pairs of 1..128-byte strings.
  def decode(:labels, value, path) do
    if is_map(value) and map_size(value) <= 16 and
         Enum.all?(value, fn {k, v} -> label?(k) and label?(v) end),
       do: {:ok, value},
       else: invalid(path)
  end

  def decode(:json, value, _), do: {:ok, native_json(value)}
  def decode(_, value, _), do: {:ok, value}
  defp label?(b), do: is_binary(b) and byte_size(b) in 1..128

  defp native_json(nil), do: :null

  defp native_json(value) when is_map(value),
    do: Map.new(value, fn {k, v} -> {k, native_json(v)} end)

  defp native_json(value) when is_list(value), do: Enum.map(value, &native_json/1)
  defp native_json(value), do: value

  defp invalid(path),
    do:
      {:error,
       [A.diagnostic(:invalid_type, path, "Use the type and bounds declared in the schema.")]}

  def project({:object, fields}) do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => Map.new(fields, fn {key, kind} -> {to_string(key), project(kind)} end),
      "required" =>
        fields
        |> Enum.reject(fn {_, kind} -> match?({:optional, _}, kind) end)
        |> Enum.map(fn {key, _} -> to_string(key) end)
        |> Enum.sort()
    }
  end

  def project({:optional, kind}), do: project(kind)

  def project(:step),
    do: %{
      "oneOf" =>
        Enum.map(
          [:operation, :gate, :loop, :wait, :sleep, :child, :map, :service],
          &project(:loom_protocol.step_descriptor(&1))
        )
    }

  def project(:definition), do: %{"$ref" => "#/$defs/definition"}
  def project(:condition), do: %{"$ref" => "#/$defs/condition"}

  def project(:run_if) do
    step = %{"step" => project(:id)}

    with_step = fn %{"properties" => p, "required" => r} = s ->
      %{s | "properties" => Map.merge(p, step), "required" => Enum.sort(["step" | r])}
    end

    %{
      "oneOf" => [
        with_step.(project(:loom_protocol.condition_descriptor())),
        with_step.(project(:loom_protocol.group_descriptor()))
      ]
    }
  end

  def project(:labels),
    do: %{
      "type" => "object",
      "maxProperties" => 16,
      "propertyNames" => %{"minLength" => 1, "maxLength" => 128, "x-max-utf8-bytes" => 128},
      "additionalProperties" => %{
        "type" => "string",
        "minLength" => 1,
        "maxLength" => 128,
        "x-max-utf8-bytes" => 128
      }
    }

  def project(:version), do: %{"const" => 1}
  def project(:id), do: Map.put(project({:text, 256}), "minLength", 1)

  def project({:text, max}),
    do: %{"type" => "string", "maxLength" => max, "x-max-utf8-bytes" => max}

  def project({:integer, min, max}),
    do: %{"type" => "integer", "minimum" => min, "maximum" => max}

  def project({:enum, values}), do: %{"enum" => Enum.map(values, &to_string/1)}

  def project({:list, kind, min, max}),
    do: %{"type" => "array", "minItems" => min, "maxItems" => max, "items" => project(kind)}

  def project(:json),
    do: %{
      "description" =>
        "Bounded native JSON, depth at most 24; native validation enforces byte and node limits."
    }

  # The recursive condition shape, referenced as #/$defs/condition.
  def condition_definition,
    do: %{
      "oneOf" => [
        project(:loom_protocol.condition_descriptor()),
        project(:loom_protocol.group_descriptor())
        |> Map.put("minProperties", 1)
        |> Map.put("maxProperties", 1)
      ]
    }

  # Deliberately small documented JSON Schema subset for public operation inputs
  # and outputs. Reject unknown keywords at host startup, never silently ignore.
  def valid_contract?(schema), do: valid_schema?(schema, 0)

  defp valid_schema?(s, depth) when is_map(s) and depth <= 8 do
    keys =
      ~w(type properties required additionalProperties items enum minLength maxLength minimum maximum maxItems)

    Enum.all?(Map.keys(s), &(&1 in keys)) and
      s["type"] in ~w(object array string integer number boolean null) and
      (not Map.has_key?(s, "properties") or
         (is_map(s["properties"]) and map_size(s["properties"]) <= 64 and
            Enum.all?(s["properties"], fn {k, v} ->
              is_binary(k) and byte_size(k) <= 256 and valid_schema?(v, depth + 1)
            end))) and
      (not Map.has_key?(s, "items") or valid_schema?(s["items"], depth + 1)) and
      (not Map.has_key?(s, "required") or
         (is_list(s["required"]) and
            Enum.all?(
              s["required"],
              &(is_binary(&1) and Map.has_key?(s["properties"] || %{}, &1))
            ))) and
      (not Map.has_key?(s, "additionalProperties") or is_boolean(s["additionalProperties"])) and
      (not Map.has_key?(s, "enum") or (is_list(s["enum"]) and length(s["enum"]) in 1..64)) and
      Enum.all?(
        ~w(minLength maxLength maxItems),
        &(not Map.has_key?(s, &1) or (is_integer(s[&1]) and s[&1] >= 0))
      ) and
      Enum.all?(~w(minimum maximum), &(not Map.has_key?(s, &1) or is_number(s[&1])))
  end

  defp valid_schema?(_, _), do: false

  def check_input(_, nil, _), do: []

  def check_input(value, schema, path) do
    if matches?(value, schema) do
      object =
        if is_map(value) and schema["type"] == "object" do
          fields = schema["properties"] || %{}

          missing =
            for k <- schema["required"] || [],
                not Map.has_key?(value, k),
                do:
                  A.diagnostic(:input_required, path ++ [k], "Add the required operation input.")

          extra =
            if schema["additionalProperties"] == false do
              for k <- Map.keys(value) -- Map.keys(fields),
                  do:
                    A.diagnostic(
                      :input_unknown_field,
                      path ++ [k],
                      "Remove the undeclared operation input."
                    )
            else
              []
            end

          missing ++
            extra ++
            Enum.flat_map(Enum.sort(value), fn {k, v} ->
              check_input(v, fields[k], path ++ [k])
            end)
        else
          []
        end

      items =
        if is_list(value) and schema["items"],
          do:
            Enum.flat_map(Enum.with_index(value), fn {v, i} ->
              check_input(v, schema["items"], path ++ [i])
            end),
          else: []

      object ++ items
    else
      [A.diagnostic(:input_mismatch, path, "Match the declared operation input type and bounds.")]
    end
  end

  defp matches?(v, s) do
    type =
      case s["type"] do
        "object" -> is_map(v)
        "array" -> is_list(v)
        "string" -> is_binary(v)
        "integer" -> is_integer(v)
        "number" -> is_number(v)
        "boolean" -> is_boolean(v)
        "null" -> v in [nil, :null]
        _ -> false
      end

    type and (not Map.has_key?(s, "enum") or v in s["enum"]) and
      (not is_binary(v) or
         (String.length(v) >= (s["minLength"] || 0) and
            String.length(v) <= (s["maxLength"] || 131_072))) and
      (not is_number(v) or (v >= (s["minimum"] || v) and v <= (s["maximum"] || v))) and
      (not is_list(v) or length(v) <= (s["maxItems"] || 16_384))
  end
end
