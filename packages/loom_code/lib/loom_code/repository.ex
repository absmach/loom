# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.Repository do
  @moduledoc false
  alias Loom.Code.Process, as: Command

  def settings(envelope, config) do
    id = envelope.input["workflow"]["repository"]
    repository = Map.fetch!(config.repositories, id)
    # Workflow IDs are engine-generated digests. Do not accept paths from inputs.
    true = Regex.match?(~r/^wf-[a-f0-9]{64}$/, envelope.workflow_id)
    worktree = Path.join(config.workspace_root, envelope.workflow_id)
    {repository, worktree}
  end

  def git!(path, args, config) do
    case Command.run("git", ["-c", "core.hooksPath=/dev/null" | args], runtime(path, config)) do
      {:ok, %{output: output}} -> String.trim(output)
      {:error, reason} -> raise "git failed: #{inspect(reason)}"
    end
  end

  def runtime(path, config),
    do: %{
      cwd: path,
      timeout_ms: config.timeout_ms,
      max_output_bytes: config.max_output_bytes,
      env: %{
        "GIT_TERMINAL_PROMPT" => "0",
        "GIT_AUTHOR_NAME" => "Loom Code",
        "GIT_AUTHOR_EMAIL" => "loom-code@localhost",
        "GIT_COMMITTER_NAME" => "Loom Code",
        "GIT_COMMITTER_EMAIL" => "loom-code@localhost"
      }
    }

  def create!(repository, worktree, config) do
    base =
      git!(repository.path, ["rev-parse", "--verify", repository.base_ref <> "^{commit}"], config)

    File.mkdir_p!(Path.dirname(worktree))
    # Existing directories require reconciliation; never reset/delete another attempt.
    if File.exists?(worktree), do: raise("worktree already exists; reconcile before resubmitting")
    git!(repository.path, ["worktree", "add", "--detach", worktree, base], config)
    %{"base" => base, "approved" => false}
  end

  def tree!(worktree, config) do
    git!(worktree, ["add", "--all", "--", "."], config)
    git!(worktree, ["write-tree"], config)
  end

  def candidate!(worktree, state, config) do
    if tree!(worktree, config) != state["tree"], do: raise("files changed after review")

    commit =
      git!(
        worktree,
        ["commit-tree", state["tree"], "-p", state["base"], "-m", "Loom Code reviewed candidate"],
        config
      )

    Map.put(state, "commit", commit)
  end

  def publish!(repository, envelope, state, config) do
    commit = state["commit"]
    true = Regex.match?(~r/^[a-f0-9]{40,64}$/, commit)
    tree = git!(repository.path, ["rev-parse", "--verify", commit <> "^{tree}"], config)
    if tree != state["tree"], do: raise("candidate tree mismatch")
    branch = "refs/heads/loom-code/" <> envelope.workflow_id
    # Create-only compare-and-swap. Never move main or overwrite an existing branch.
    git!(
      repository.path,
      ["update-ref", branch, commit, String.duplicate("0", byte_size(commit))],
      config
    )

    Map.put(state, "branch", branch)
  end
end
