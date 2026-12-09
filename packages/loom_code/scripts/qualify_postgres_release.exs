# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Two independent release VMs, local fake agent and repository, no model calls.
"1" = System.fetch_env!("LOOM_PG_CODE_TEST")
{:ok, _} = Application.ensure_all_started(:loom_code)
false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))
{:error, :bad_name} = :code.lib_dir(:mnesia)
:non_existing = :code.which(:mnesia)

for module <- [
      :loom_store_mnesia,
      :loom_store_import,
      :loom_store_legacy,
      :loom_import,
      :loom_effects_mnesia,
      :loom_outbox_mnesia
    ] do
  :non_existing = :code.which(module)
end

# Load the trusted product vocabulary before hydrating retained product records.
{:ok, modules} = :application.get_key(:loom_code, :modules)
:ok = :code.ensure_modules_loaded(modules)

defmodule PostgresReleaseFixture do
  def authorize(_, _, _, _), do: :allow
  def execute(:plan, _, _), do: {:ok, %{"plan" => "Update the local fixture"}}

  def execute(:code, request, _) do
    File.write!(Path.join(request.worktree, "value.txt"), "qualified\n")
    {:ok, %{"summary" => "Updated fixture"}}
  end

  def execute(:review, _, _), do: {:ok, %{"approved" => true, "feedback" => "Accepted"}}

  def git(root, args) do
    {text, 0} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
    String.trim(text)
  end
end

root = System.fetch_env!("LOOM_PG_CODE_RELEASE_ROOT")
phase = System.fetch_env!("LOOM_PG_CODE_RELEASE_PHASE")
repo = Path.join(root, "repository")
evidence = Path.join(root, "evidence.term")

if phase == "create" do
  File.mkdir!(repo)
  PostgresReleaseFixture.git(repo, ["init", "-b", "main"])
  PostgresReleaseFixture.git(repo, ["config", "user.name", "PostgreSQL release fixture"])
  PostgresReleaseFixture.git(repo, ["config", "user.email", "fixture@localhost"])
  File.write!(Path.join(repo, "value.txt"), "initial\n")
  PostgresReleaseFixture.git(repo, ["add", "."])
  PostgresReleaseFixture.git(repo, ["commit", "-m", "Initial fixture"])
end

config = %{
  host: "127.0.0.1",
  port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
  database: "loom_pg6_code_release",
  username: "loom_runtime",
  password: System.fetch_env!("LOOM_PG_TEST_RUNTIME_PASSWORD"),
  tls: :local
}

{:ok, pool} = Loom.Postgres.start_pool(:code_release_pool, config)

{:ok, instance} =
  Loom.Code.start_link(
    id: "code-release",
    storage: {:postgres, pool},
    authorization: %{module: PostgresReleaseFixture, options: %{}},
    coding: %{
      repositories: %{"repo" => %{path: repo, checks: [{"git", ["diff", "--check"]}]}},
      workspace_root: Path.join(root, "worktrees"),
      agent: %{module: PostgresReleaseFixture, options: %{}},
      receipt_key: String.duplicate("release-fixture-", 3)
    }
  )

%{store: {:loom_store_pg, _}} = :loom_instance.dependencies(instance)

context = %{
  schema_version: 1,
  scope: %{application: "code", tenant: "fixture", resource: "repo"},
  actor: %{id: "fixture", authority_ref: "fixture"}
}

{:ok, receipt} =
  Loom.Code.submit(instance, context, "release", "repo", "Update fixture", max_rounds: 1)

case phase do
  "create" ->
    {:ok, gate} =
      Loom.Testing.await_status(instance, context, receipt.workflow_id, :waiting_for_approval)

    {:ok, decision} =
      Loom.Workflow.decision(gate, "approval", "release-approve", :approve, "fixture")

    {:ok, approved} = Loom.decide_gate(instance, context, decision)

    {:ok, completed} =
      Loom.Testing.await_status(instance, context, receipt.workflow_id, :completed)

    File.write!(evidence, :erlang.term_to_binary({receipt, decision, approved, completed}))

  "reopen" ->
    {^receipt, decision, approved, completed} =
      evidence |> File.read!() |> :erlang.binary_to_term([:safe])

    {:ok, ^completed} = Loom.get(instance, context, receipt.workflow_id)
    {:ok, ^approved} = Loom.decide_gate(instance, context, decision)
    {:ok, %{workflows: [_]}} = Loom.list(instance, context)
    publish = Enum.find(completed.steps, &(&1.id == "publish")).output
    "qualified" = PostgresReleaseFixture.git(repo, ["show", publish["branch"] <> ":value.txt"])
end

false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))
Supervisor.stop(instance)
:ok = Loom.Postgres.stop_pool(pool)
IO.puts("PostgreSQL coding release #{phase} passed with Mnesia stopped")
