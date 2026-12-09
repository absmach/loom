# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.Inspection do
  @moduledoc """
  Read-only product evidence for the dashboard's bounded inspection contract.
  The host must authorize artifact/source access before calling `fetch/4` and pass
  its trusted repository catalog (never browser or operation-output paths).
  Native attempt permission is checked before and after optional Git extraction.
  No worktree files, checks, agents, hooks or textconv/external diff tools are run.
  """
  @operations ~w(code.workspace code.plan code.code code.validate code.review code.candidate code.publish)

  def fetch(instance, context, target, repositories \\ %{}) do
    with {:ok, evidence} <- read(instance, context, target),
         true <- evidence.operation in @operations and evidence.operation_version == "2",
         {:ok, panels} <- panels(evidence, Map.get(repositories, context.scope.resource)),
         {:ok, current} <- read(instance, context, target),
         true <- current == evidence do
      {:ok,
       %{
         schema_version: 1,
         target: Map.take(target, [:workflow_id, :step_id, :attempt_id]),
         panels: panels
       }}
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

  defp panels(%{output_available: false}, _), do: {:ok, []}
  defp panels(%{output_omitted: true}, _), do: {:ok, []}

  defp panels(
         %{
           output: %{
             "tree" => tree,
             "validation" => %{"provenance" => %{"subject_digest" => recorded}}
           }
         },
         _
       )
       when tree != recorded, do: {:error, :unavailable}

  defp panels(%{output: output}, repository) when is_map(output) do
    facts =
      for {key, label} <- [
            {"base", "Base commit"},
            {"tree", "Evaluated tree"},
            {"commit", "Candidate commit"},
            {"branch", "Published branch"}
          ],
          value = output[key],
          is_binary(value),
          do: %{label: label, value: value}

    facts =
      if Map.has_key?(output, "approved"),
        do: facts ++ [%{label: "Recorded review", value: review(output["approved"])}],
        else: facts

    checks =
      case output["validation"] do
        %{"checks" => checks} when is_list(checks) and length(checks) <= 4 ->
          checks
          |> Enum.with_index(1)
          |> Enum.map(fn {check, n} ->
            %{
              label: "Validation check #{n}",
              status: status(check["passed"]),
              detail: bounded_text(check["output"] || "", 1024)
            }
          end)

        _ ->
          [
            %{
              label: "Validation",
              status: :unknown,
              detail: "No recorded validation result for this attempt."
            }
          ]
      end

    panels = [
      %{id: "code-candidate", title: "Coding evidence", kind: :facts, items: facts},
      %{
        id: "code-checks",
        title: "Recorded validation",
        kind: :checks,
        items: checks,
        provenance: provenance(output)
      }
    ]

    panels =
      if is_binary(output["feedback"]),
        do:
          panels ++
            [
              %{
                id: "code-review",
                title: "Review feedback",
                kind: :text,
                text: bounded_text(output["feedback"], 1024),
                truncated: byte_size(output["feedback"]) > 1024
              }
            ],
        else: panels

    panels =
      if object?(output["base"]) and object?(output["tree"]),
        do: panels ++ [diff(repository, output["base"], output["tree"])],
        else: panels

    {:ok, panels}
  end

  defp panels(_, _), do: {:ok, []}

  defp provenance(%{
         "tree" => tree,
         "validation" => %{"provenance" => %{"subject_digest" => tree} = value}
       }) do
    for key <- [
          :evaluator,
          :version,
          :subject_label,
          :subject_digest,
          :source_attempt_id,
          :recorded_at_unix_ms,
          :environment
        ],
        into: %{},
        do: {key, value[Atom.to_string(key)]}
  end

  defp provenance(_), do: nil
  defp review(true), do: "Approved"
  defp review(false), do: "Not approved"
  defp review(_), do: "Unknown"
  defp status(true), do: :passed
  defp status(false), do: :failed
  defp status(_), do: :unknown

  defp object?(value),
    do: is_binary(value) and Regex.match?(~r/\A(?:[a-f0-9]{40}|[a-f0-9]{64})\z/, value)

  defp diff(%{path: path}, base, tree) when is_binary(path) do
    # Read immutable objects from the configured repository, never the current
    # index/worktree or a path returned by an agent. Pin git-dir to this catalog.
    args = [
      "--no-pager",
      "--git-dir=" <> Path.join(Path.expand(path), ".git"),
      "-c",
      "core.hooksPath=/dev/null",
      "diff",
      "--no-ext-diff",
      "--no-textconv",
      "--no-color",
      "--no-renames",
      "--no-relative",
      "--src-prefix=a/",
      "--dst-prefix=b/",
      base <> "^{tree}",
      tree,
      "--"
    ]

    case Loom.Code.Process.run("git", args, %{
           cwd: path,
           timeout_ms: 1000,
           max_output_bytes: 8192,
           env: %{
             "GIT_TERMINAL_PROMPT" => "0",
             "GIT_OPTIONAL_LOCKS" => "0",
             "GIT_NO_REPLACE_OBJECTS" => "1"
           }
         }) do
      {:ok, %{output: output}} -> diff_panel(output, false)
      {:error, %{reason: "output_limit", output: output}} -> diff_panel(output, true)
      _ -> missing_diff()
    end
  rescue
    _ -> missing_diff()
  end

  defp diff(_, _, _), do: missing_diff()
  defp diff_panel("[non-UTF-8 process output]", _), do: missing_diff()

  defp diff_panel(output, truncated) do
    lines = String.split(output, "\n")
    text = lines |> Enum.take(200) |> Enum.join("\n") |> bounded_text(8192)

    %{
      id: "code-diff",
      title: "Recorded tree diff",
      kind: :diff,
      text: text,
      truncated: truncated or length(lines) > 200 or byte_size(text) < byte_size(output)
    }
  end

  defp missing_diff,
    do: %{
      id: "code-diff",
      title: "Recorded tree diff",
      kind: :facts,
      items: [
        %{
          label: "Availability",
          value:
            "Unavailable. The configured repository or recorded Git objects could not be read within the inspection limit."
        }
      ]
    }

  defp bounded_text(value, max) when is_binary(value) do
    true = String.valid?(value)
    if byte_size(value) <= max, do: value, else: trim_utf8(binary_part(value, 0, max))
  end

  defp trim_utf8(value) do
    if String.valid?(value),
      do: value,
      else: trim_utf8(binary_part(value, 0, byte_size(value) - 1))
  end
end
