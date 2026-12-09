# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.Artifacts do
  @moduledoc """
  Read-only candidate patch export from retained version-2 coding evidence.

  The host must authorize source/artifact disclosure before calling `patch/4`,
  including on every download. Repository paths must come from its trusted catalog.
  Native attempt access is checked before and after extraction. This helper neither
  archives files nor grants access through a saved download URL.
  """
  @max_bytes 262_144

  @doc """
  Exports a complete Git binary-capable patch, limited to 256 KiB and two seconds.

  Only completed `code.candidate` and `code.publish` version-2 attempts qualify.
  Returns bytes, filename, content type, byte size and SHA-256. Oversized/omitted
  evidence returns `{:error, :omitted}` without partial bytes. Missing objects,
  unsupported output or denied access returns `{:error, :unavailable}`.
  The host owns HTTP delivery and maps these results to its artifact catalog.
  """
  def patch(instance, context, target, repositories) do
    with {:ok, evidence} <- read(instance, context, target),
         true <-
           evidence.operation in ["code.candidate", "code.publish"] and
             evidence.operation_version == "2" and evidence.status == :completed,
         result <- extract(evidence, Map.get(repositories, context.scope.resource)),
         {:ok, current} <- read(instance, context, target),
         true <- current == evidence do
      result
    else
      _ -> {:error, :unavailable}
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    _, _ -> {:error, :unavailable}
  end

  defp read(instance, context, target),
    do: Loom.attempt(instance, context, target.workflow_id, target.step_id, target.attempt_id)

  defp extract(%{output_omitted: true}, _), do: {:error, :omitted}

  defp extract(%{output_available: true, output: output}, %{path: path})
       when is_map(output) and is_binary(path) do
    base = output["base"]
    tree = output["tree"]
    recorded = get_in(output, ["validation", "provenance", "subject_digest"])

    if object?(base) and object?(tree) and (is_nil(recorded) or recorded == tree) do
      # Pin immutable trees, never HEAD, the worktree/index or an output-supplied
      # repository path. Disable executable diff drivers and replacement objects.
      args = [
        "--no-pager",
        "--git-dir=" <> Path.join(Path.expand(path), ".git"),
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "core.fsmonitor=false",
        "diff",
        "--binary",
        "--full-index",
        "--no-ext-diff",
        "--no-textconv",
        "--no-color",
        "--no-renames",
        "--no-relative",
        "--ignore-submodules=none",
        "--submodule=short",
        "--src-prefix=a/",
        "--dst-prefix=b/",
        "--unified=3",
        "--inter-hunk-context=0",
        "--output-indicator-new=+",
        "--output-indicator-old=-",
        "--output-indicator-context= ",
        base <> "^{tree}",
        tree <> "^{tree}",
        "--"
      ]

      case Loom.Code.Process.run("git", args, %{
             cwd: path,
             timeout_ms: 2000,
             max_output_bytes: @max_bytes,
             env: %{
               "GIT_TERMINAL_PROMPT" => "0",
               "GIT_OPTIONAL_LOCKS" => "0",
               "GIT_NO_REPLACE_OBJECTS" => "1"
             }
           }) do
        {:ok, %{output: "[non-UTF-8 process output]"}} ->
          {:error, :unavailable}

        {:ok, %{output: bytes}} ->
          {:ok,
           %{
             bytes: bytes,
             filename: "candidate-#{tree}.patch",
             content_type: "text/plain; charset=utf-8",
             byte_size: byte_size(bytes),
             sha256: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
           }}

        {:error, %{reason: "output_limit"}} ->
          {:error, :omitted}

        _ ->
          {:error, :unavailable}
      end
    else
      {:error, :unavailable}
    end
  end

  defp extract(_, _), do: {:error, :unavailable}

  defp object?(value),
    do: is_binary(value) and Regex.match?(~r/\A(?:[a-f0-9]{40}|[a-f0-9]{64})\z/, value)
end
