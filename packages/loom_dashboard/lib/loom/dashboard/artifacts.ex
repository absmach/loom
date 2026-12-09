# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Artifacts do
  @moduledoc false

  def list(resolver, access, target, callback \\ :artifact_links) do
    if function_exported?(resolver, callback, 2) do
      case apply(resolver, callback, [access, target]) do
        {:ok, entries} when is_list(entries) ->
          # Inspect no more than the contract limit plus one, even for a large catalog.
          entries = Enum.take(entries, 21)

          if length(entries) <= 20 and Enum.all?(entries, &valid?/1),
            do: %{
              entries: entries |> Enum.with_index() |> Enum.map(&normalize(&1, target)),
              error: false
            },
            else: unavailable()

        _ ->
          unavailable()
      end
    end
  rescue
    _ -> unavailable()
  catch
    _, _ -> unavailable()
  end

  defp valid?(%{label: label} = entry) do
    status = Map.get(entry, :status, :available)
    path = Map.get(entry, :path)
    size = Map.get(entry, :byte_size)
    digest = Map.get(entry, :sha256)

    text?(label, 160) and
      if status == :available do
        text?(path, 2048) and local_path?(path) and
          (is_nil(size) or (is_integer(size) and size >= 0 and size <= 9_007_199_254_740_991)) and
          (is_nil(digest) or (is_binary(digest) and Regex.match?(~r/\A[a-f0-9]{64}\z/, digest)))
      else
        status in [:omitted, :expired, :unavailable] and is_nil(path) and is_nil(size) and
          is_nil(digest)
      end
  end

  defp valid?(_), do: false

  defp normalize({entry, index}, target) do
    entry =
      Map.merge(
        %{status: :available, path: nil, byte_size: nil, sha256: nil},
        Map.take(entry, [:label, :path, :status, :byte_size, :sha256])
      )

    id =
      :crypto.hash(:sha256, :erlang.term_to_binary({target, index, entry.label, entry.path}))
      |> Base.encode16(case: :lower)

    Map.put(entry, :id, "artifact-" <> id)
  end

  defp text?(value, limit),
    do: is_binary(value) and byte_size(value) in 1..limit and String.valid?(value)

  defp local_path?(path) do
    # Check the decoded authority prefix, backslashes and control bytes too.
    decoded = URI.decode(path)

    String.starts_with?(decoded, "/") and not String.starts_with?(decoded, "//") and
      not Regex.match?(~r/[\\\x00-\x20\x7f]/u, decoded) and
      match?(%URI{scheme: nil, host: nil, fragment: nil}, URI.parse(path))
  end

  defp unavailable, do: %{entries: [], error: true}
end
