defmodule Loom.Dashboard.Artifacts do
  @moduledoc false

  def list(resolver, access, target) do
    if function_exported?(resolver, :artifact_links, 2) do
      case resolver.artifact_links(access, target) do
        {:ok, entries} when is_list(entries) ->
          # Inspect no more than the contract limit plus one, even for a large catalog.
          entries = Enum.take(entries, 21)

          if length(entries) <= 20 and Enum.all?(entries, &valid?/1),
            do: %{entries: Enum.map(entries, &Map.take(&1, [:label, :path])), error: false},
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

  defp valid?(%{label: label, path: path}) do
    text?(label, 160) and text?(path, 2048) and local_path?(path)
  end

  defp valid?(_), do: false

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
