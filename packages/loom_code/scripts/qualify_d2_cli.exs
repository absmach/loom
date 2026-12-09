# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Explicit opt-in: mix run scripts/qualify_d2_cli.exs --codex-chatgpt
# Three CLI turns (plan/code/review), one round, no approval or publication.
unless System.argv() == ["--codex-chatgpt"],
  do: raise("Select --codex-chatgpt explicitly; this uses the local CLI account quota")

defmodule D2CLI.Policy do
  @behaviour Loom.Authorization
  def authorize(:gate_decision, _, _, _), do: :deny
  def authorize(_, %{actor: %{authority_ref: "d2-fixture"}}, _, _), do: :allow
  def authorize(_, _, _, _), do: :deny
end

defmodule D2CLI.Redactor do
  @behaviour Loom.Activity
  def redact(record, _) do
    {:ok, Map.update!(record, :text, &String.replace(&1, "d2-fixture-secret", "[REDACTED]"))}
  end
end

defmodule D2CLI do
  def run do
    {login, 0} = System.cmd("codex", ["login", "status"], stderr_to_stdout: true)

    unless String.contains?(login, "ChatGPT"),
      do: raise("A ChatGPT CLI login is required; API-key login is not allowed")

    # The fixture must not accidentally select API-key billing from inherited env.
    System.delete_env("CODEX_API_KEY")
    System.delete_env("OPENAI_API_KEY")
    {version, 0} = System.cmd("codex", ["--version"], stderr_to_stdout: true)
    root = Path.join(System.tmp_dir!(), "loom-d2-cli-#{System.system_time(:nanosecond)}")
    repo = Path.join(root, "repository")
    File.mkdir_p!(repo)
    git!(repo, ["init", "-b", "main"])
    git!(repo, ["config", "user.name", "D2 fixture"])
    git!(repo, ["config", "user.email", "d2@example.test"])
    File.write!(Path.join(repo, "value.txt"), "initial\n")
    git!(repo, ["add", "value.txt"])
    git!(repo, ["commit", "-m", "fixture"])
    base = git!(repo, ["rev-parse", "HEAD"])

    context = %{
      schema_version: 1,
      scope: %{application: "code", tenant: "d2", resource: "fixture"},
      actor: %{id: "d2-operator", authority_ref: "d2-fixture"}
    }

    {:ok, instance} =
      Loom.Code.start_link(
        id: "d2-cli-#{System.unique_integer([:positive])}",
        storage: :ets,
        authorization: %{module: D2CLI.Policy, options: %{}},
        activity: %{module: D2CLI.Redactor, options: %{}},
        coding: %{
          repositories: %{
            "fixture" => %{
              path: repo,
              checks: [
                {"python3",
                 [
                   "-c",
                   "from pathlib import Path; assert Path('value.txt').read_text() == 'good\\n'; print('validation passed d2-fixture-secret')"
                 ]}
              ]
            }
          },
          workspace_root: Path.join(root, "worktrees"),
          timeout_ms: 180_000,
          agent: %{
            module: Loom.Code.CLIAgent,
            options: %{provider: :codex, extra_args: ["--ephemeral", "--ignore-user-config"]}
          }
        }
      )

    try do
      {:ok, %{workflow_id: id}} =
        Loom.Code.submit(
          instance,
          context,
          "d2-cli",
          "fixture",
          "In the code stage only, change value.txt to exactly good followed by a newline. " <>
            "Plan briefly. In review, inspect value.txt and the validation result. " <>
            "Do not create other files or delegate to other agents.",
          max_rounds: 1
        )

      IO.puts("D2 CLI started: #{root}")

      {snapshot, seen_live} =
        poll(instance, context, id, %{}, System.monotonic_time(:millisecond) + 550_000)

      unless snapshot.status == :waiting_for_approval,
        do:
          raise(
            "CLI workflow stopped at #{snapshot.status}; inspect scoped evidence in the retained fixture"
          )

      reports =
        for step <- snapshot.steps, step.id in ["plan", "code-1", "validate-1", "review-1"] do
          attempt = List.last(step.attempts).attempt_id
          {:ok, evidence} = Loom.attempt(instance, context, id, step.id, attempt)
          {:ok, page} = Loom.activity(instance, context, id, step.id, attempt)
          true = evidence.status == :completed and length(page.entries) > 0
          true = Enum.all?(page.entries, &(&1.redaction == :applied))
          false = inspect(page.entries) =~ "d2-fixture-secret"
          # Re-read from a midpoint as a disconnected consumer; compare sequence identities.
          cursor = div(page.last_sequence, 2)

          {:ok, resumed} =
            Loom.activity(instance, context, id, step.id, attempt, after_sequence: cursor)

          true = resumed.entries == Enum.filter(page.entries, &(&1.sequence > cursor))

          if step.id != "validate-1" do
            true = Map.get(seen_live, step.id, false)
            true = Enum.any?(page.entries, &(&1.text == "turn.completed"))
            true = List.last(page.entries).text == "agent.completed"
          end

          %{
            step: step.id,
            records: length(page.entries),
            provider_activity_while_running: Map.get(seen_live, step.id, false),
            reconnect_matches: true,
            labels: Enum.map(page.entries, & &1.text)
          }
        end

      true = git!(repo, ["rev-parse", "HEAD"]) == base

      result = %{
        result: "passed",
        provider: "codex CLI / ChatGPT login",
        cli_version: String.trim(version),
        workflow_status: snapshot.status,
        calls: 3,
        root: root,
        steps: reports
      }

      bytes = result |> :json.encode() |> IO.iodata_to_binary()
      File.write!(Path.join(root, "qualification.json"), bytes <> "\n")
      IO.puts(bytes)
    after
      Supervisor.stop(instance)
    end
  end

  defp poll(instance, context, id, seen, deadline) do
    true = System.monotonic_time(:millisecond) < deadline
    {:ok, snapshot} = Loom.get(instance, context, id)

    seen =
      Enum.reduce(snapshot.steps, seen, fn step, seen ->
        case List.last(step.attempts) do
          %{attempt_id: attempt, status: :running} ->
            {:ok, page} = Loom.activity(instance, context, id, step.id, attempt)

            if Enum.any?(
                 page.entries,
                 &(String.starts_with?(&1.text, "thread.") or
                     String.starts_with?(&1.text, "turn."))
               ), do: Map.put(seen, step.id, true), else: seen

          _ ->
            seen
        end
      end)

    if snapshot.status in [:running] do
      Process.sleep(100)
      poll(instance, context, id, seen, deadline)
    else
      {snapshot, seen}
    end
  end

  defp git!(repo, args) do
    {output, 0} =
      System.cmd("git", ["-c", "core.hooksPath=/dev/null" | args],
        cd: repo,
        stderr_to_stdout: true
      )

    String.trim(output)
  end
end

D2CLI.run()
