# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.FixtureAgent do
  @behaviour Loom.Code.Agent
  def execute(stage, request, options) do
    send(options.owner, {:agent, stage, request, self()})

    case {stage, Map.get(options, :mode)} do
      {:code, :blocked} ->
        receive do
          :finish -> :ok
        end

      {:code, :process} ->
        Loom.Code.Process.run("sleep", ["60"], %{
          cwd: request.worktree,
          timeout_ms: 60_000,
          max_output_bytes: 1024,
          guard_pid_fun: fn pid -> send(options.owner, {:guard, pid}) end
        })

      {:code, :crash} ->
        raise "provider lost after starting"

      _ ->
        :ok
    end

    case stage do
      :plan ->
        {:ok, %{"plan" => "Update value.txt, validate and review."}}

      :code ->
        good =
          Map.get(options, :mode) != :stalled and
            (Map.get(options, :mode) != :repair or Map.has_key?(request.state, "feedback"))

        File.write!(
          Path.join(request.worktree, "value.txt"),
          if(good, do: "good\n", else: "bad\n")
        )

        if Map.get(options, :mode) == :large_artifact,
          do:
            File.write!(
              Path.join(request.worktree, "large.txt"),
              String.duplicate("fixture line with content\n", 2000)
            )

        {:ok, %{"summary" => "updated"}}

      :review ->
        good = File.read!(Path.join(request.worktree, "value.txt")) == "good\n"

        if Map.get(options, :mode) == :tamper,
          do: File.write!(Path.join(request.worktree, "value.txt"), "unreviewed\n")

        {:ok,
         %{
           "approved" => good,
           "feedback" => if(good, do: "Accepted", else: "Use good instead of bad")
         }}
    end
  end
end

defmodule Loom.Code.FixturePolicy do
  @behaviour Loom.Authorization
  def authorize(
        :gate_decision,
        %{actor: %{authority_ref: "trusted"}},
        %{command: %{receipt_ref: "reviewed-by-human"}},
        _
      ),
      do: :allow

  def authorize(:gate_decision, _, _, _), do: :deny
  def authorize(_, %{actor: %{authority_ref: "trusted"}}, _, _), do: :allow
  def authorize(_, _, _, _), do: :deny
end

defmodule Loom.Code.WorkflowTest do
  use ExUnit.Case, async: false

  setup do
    root =
      Path.join(
        System.tmp_dir!(),
        "loom-code-#{System.unique_integer([:positive])}-#{System.system_time(:nanosecond)}"
      )

    repo = Path.join(root, "repository")
    File.mkdir_p!(repo)
    git!(repo, ["init", "-b", "main"])
    git!(repo, ["config", "user.name", "Fixture"])
    git!(repo, ["config", "user.email", "fixture@example.test"])
    File.write!(Path.join(repo, "value.txt"), "initial\n")
    File.write!(Path.join(repo, "mix.lock"), "%{}\n")
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-m", "initial"])
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root, repo: repo, base: git!(repo, ["rev-parse", "HEAD"])}
  end

  test "repair, exact-candidate approval and publication all run as native steps", fixture do
    instance = start(fixture, :repair)
    command = "repair"

    {:ok, %{workflow_id: id}} =
      Loom.Code.submit(instance, context(), command, "repo", "Update the value")

    assert {:ok, %{workflow_id: ^id}} =
             Loom.Code.submit(instance, context(), command, "repo", "Update the value")

    snapshot = await(instance, id, :waiting_for_approval)

    assert Enum.map(snapshot.steps, & &1.id) == [
             "workspace",
             "plan",
             "code-1",
             "validate-1",
             "review-1",
             "code-2",
             "validate-2",
             "review-2",
             "candidate",
             "approval",
             "publish"
           ]

    assert step(snapshot, "review-1").output["approved"] == false
    assert step(snapshot, "review-2").output["approved"] == true
    candidate = step(snapshot, "candidate").output
    assert git!(fixture.repo, ["rev-parse", "HEAD"]) == fixture.base

    refute match?(
             {_, 0},
             System.cmd("git", ["show-ref", "--verify", "refs/heads/loom-code/" <> id],
               cd: fixture.repo,
               stderr_to_stdout: true
             )
           )

    {:ok, bad} = Loom.Workflow.decision(snapshot, "approval", "approval", :approve, "invented")
    assert {:error, %{code: :forbidden}} = Loom.decide_gate(instance, context(), bad)

    {:ok, decision} =
      Loom.Workflow.decision(snapshot, "approval", "approval", :approve, "reviewed-by-human")

    assert {:error, %{code: :stale_gate}} =
             Loom.decide_gate(instance, context(), %{
               decision
               | candidate_digest: String.duplicate("0", 64)
             })

    assert {:ok, receipt} = Loom.Code.decide_gate(instance, context(), decision)
    done = await(instance, id, :completed)
    assert {:ok, ^receipt} = Loom.decide_gate(instance, context(), decision)
    output = step(done, "publish").output
    assert output["commit"] == candidate["commit"]
    assert git!(fixture.repo, ["rev-parse", output["branch"]]) == candidate["commit"]
    assert git!(fixture.repo, ["show", output["branch"] <> ":value.txt"]) == "good"
    assert git!(fixture.repo, ["rev-parse", "HEAD"]) == fixture.base
    assert {:ok, %{events: events}} = Loom.events(instance, context(), id, limit: 100)
    assert Enum.any?(events, &(&1.type == "workflow_gate_decided"))
  end

  test "approved first round skips later agent calls", fixture do
    instance = start(fixture, :good)
    {:ok, %{workflow_id: id}} = Loom.Code.submit(instance, context(), "good", "repo", "Update")
    snapshot = await(instance, id, :waiting_for_approval)
    assert step(snapshot, "code-2").repair.status == :satisfied
    assert step(snapshot, "code-2").attempt_count == 0
    assert_receive {:agent, :plan, _, _}
    assert_receive {:agent, :code, _, _}
    assert_receive {:agent, :review, _, _}
    refute_receive {:agent, _, _, _}, 50
  end

  test "repeated candidate stops before another coding call", fixture do
    instance = start(fixture, :stalled)

    {:ok, %{workflow_id: id}} =
      Loom.Code.submit(instance, context(), "stalled", "repo", "Update", max_rounds: 4)

    snapshot = await(instance, id, :failed)
    assert step(snapshot, "code-2").repair.repairs_used == 1
    assert step(snapshot, "code-3").repair.reason == :repeated_candidate
    assert step(snapshot, "code-3").attempt_count == 0
    assert step(snapshot, "publish").status == :cancelled
    assert_receive {:agent, :code, _, _}
    assert_receive {:agent, :code, _, _}
    refute_receive {:agent, :code, _, _}, 50
  end

  test "exhausted repair and reviewer edits cannot reach publication", fixture do
    instance = start(fixture, :tamper)

    {:ok, %{workflow_id: id}} =
      Loom.Code.submit(instance, context(), "tamper", "repo", "Update", max_rounds: 1)

    snapshot = await(instance, id, :failed)
    assert step(snapshot, "candidate").output["reason"] == "repair_limit_exhausted"
    assert step(snapshot, "publish").status == :cancelled
  end

  test "cancel during an agent mutation suspends instead of claiming no effect", fixture do
    instance = start(fixture, :blocked)
    {:ok, %{workflow_id: id}} = Loom.Code.submit(instance, context(), "blocked", "repo", "Update")
    assert_receive {:agent, :code, _, worker}, 5000
    snapshot = await_step(instance, id, "code-1", :running)
    command = Loom.Workflow.cancellation(snapshot, "stop", "operator request")
    assert {:ok, receipt} = Loom.cancel(instance, context(), command)
    snapshot = await(instance, id, :suspended)
    refute Process.alive?(worker)
    assert step(snapshot, "code-1").status == :uncertain
    assert {:ok, ^receipt} = Loom.cancel(instance, context(), command)
    assert step(snapshot, "publish").status == :cancelled
  end

  test "cancelling a process-backed operation waits for cleanup without swallowing shutdown",
       fixture do
    instance = start(fixture, :process)
    {:ok, %{workflow_id: id}} = Loom.Code.submit(instance, context(), "process", "repo", "Update")
    assert_receive {:guard, guard}, 5000
    snapshot = await_step(instance, id, "code-1", :running)
    command = Loom.Workflow.cancellation(snapshot, "stop-process", "operator request")
    started = System.monotonic_time(:millisecond)
    assert {:ok, _} = Loom.cancel(instance, context(), command)
    _ = await(instance, id, :suspended)
    assert System.monotonic_time(:millisecond) - started < 4000
    poll(fn -> if not File.exists?("/proc/#{guard}"), do: true end)
  end

  test "runtime application contains only Elixir modules" do
    assert Enum.all?(Application.spec(:loom_code, :modules), fn module ->
             String.starts_with?(Atom.to_string(module), "Elixir.Loom.Code")
           end)

    assert :code.which(:loom_code_scheduler) == :non_existing
    assert :code.which(:loom_code_store) == :non_existing
  end

  test "provider exceptions suspend without replay", fixture do
    instance = start(fixture, :crash)
    {:ok, %{workflow_id: id}} = Loom.Code.submit(instance, context(), "crash", "repo", "Update")
    snapshot = await(instance, id, :suspended)
    assert step(snapshot, "code-1").status == :uncertain
    assert_receive {:agent, :code, _, _}
    refute_receive {:agent, :code, _, _}, 50
  end

  test "direct SDK submission cannot bypass the product approval gate", fixture do
    instance = start(fixture, :good)
    workflow = Loom.Code.Workflow.definition()

    steps =
      Enum.reject(workflow.steps, &(&1.id == "approval"))
      |> Enum.map(fn
        %{id: "publish"} = step -> %{step | dependencies: ["candidate"]}
        step -> step
      end)

    command =
      Loom.Workflow.submission(%{workflow | steps: steps}, "bypass", "bypass", %{
        "repository" => "repo",
        "objective" => "Update"
      })

    assert {:error, %{code: :forbidden}} = Loom.submit(instance, context(), command)

    unguarded = %{workflow | steps: Enum.map(workflow.steps, &Map.delete(&1, :repair))}

    assert {:error, %{code: :forbidden}} =
             Loom.submit(instance, context(), %{
               command
               | definition: unguarded,
                 command_id: "unguarded-repair"
             })

    assert {:error, %{code: :forbidden}} =
             Loom.Code.submit(instance, context(), "unknown", "other-repo", "Update")

    refute_receive {:agent, _, _, _}, 50
  end

  test "receipt verifies exact attempt and output", _ do
    key = :crypto.strong_rand_bytes(32)
    envelope = %{operation_id: "attempt-1", input_digest: "digest"}
    result = %{outcome: :completed, output: %{"commit" => "candidate"}}
    signed = Map.put(result, :receipt_ref, Loom.Code.Receipt.sign(envelope, result, key))
    assert Loom.Code.Receipt.valid?(envelope, signed, key)
    refute Loom.Code.Receipt.valid?(%{envelope | operation_id: "attempt-2"}, signed, key)
    refute Loom.Code.Receipt.valid?(envelope, %{signed | output: %{"commit" => "other"}}, key)
  end

  test "inspection binds recorded candidate and checks to immutable objects without publishing",
       fixture do
    instance = start(fixture, :repair)

    {:ok, %{workflow_id: id}} =
      Loom.Code.submit(instance, context(), "inspection", "repo", "Update the value")

    run = await(instance, id, :waiting_for_approval)
    candidate = step(run, "candidate")

    target = %{
      workflow_id: id,
      step_id: "candidate",
      attempt_id: hd(candidate.attempts).attempt_id
    }

    repositories = %{"repo" => %{path: fixture.repo}}
    {:ok, report} = Loom.Code.Inspection.fetch(instance, context(), target, repositories)
    assert report.target == target
    provenance = Enum.find(report.panels, &(&1.id == "code-checks")).provenance
    assert provenance.evaluator == "Loom Code validation"
    assert provenance.subject_digest == candidate.output["tree"]
    assert provenance.source_attempt_id == hd(step(run, "validate-2").attempts).attempt_id
    assert provenance.source_attempt_id != target.attempt_id
    assert byte_size(provenance.version) == 64
    assert is_integer(provenance.recorded_at_unix_ms)

    assert Enum.any?(
             provenance.environment,
             &(&1["name"] == "Git" and &1["source"] == "observed")
           )

    assert Enum.any?(
             provenance.environment,
             &(&1["name"] == "Elixir" and &1["version"] == System.version())
           )

    assert Enum.any?(
             provenance.environment,
             &(&1["kind"] == "dependency" and &1["name"] == "Loom Code")
           )

    assert provenance.environment ==
             step(run, "validate-2").output["validation"]["provenance"]["environment"]

    lock_digest = git!(fixture.repo, ["rev-parse", provenance.subject_digest <> ":mix.lock"])

    assert Enum.any?(
             provenance.environment,
             &(&1["name"] == "Candidate lockfile: mix.lock" and
                 &1["version"] == "git-sha1:" <> lock_digest and &1["source"] == "observed")
           )

    assert Enum.any?(
             provenance.environment,
             &(&1["kind"] == "image" and &1["source"] == "declared")
           )

    assert Enum.find(report.panels, &(&1.id == "code-checks")).items
           |> hd()
           |> Map.fetch!(:status) == :passed

    diff = Enum.find(report.panels, &(&1.id == "code-diff"))
    assert diff.text =~ "+good"
    assert diff.text =~ "-initial"
    refute diff.truncated

    assert Enum.find(report.panels, &(&1.id == "code-candidate")).items
           |> Enum.any?(&(&1.value == candidate.output["commit"]))

    File.write!(Path.join(fixture.root, "worktrees/#{id}/value.txt"), "unreviewed mutation")
    assert {:ok, ^report} = Loom.Code.Inspection.fetch(instance, context(), target, repositories)
    assert git!(fixture.repo, ["rev-parse", "HEAD"]) == fixture.base
    assert {:ok, %{status: :waiting_for_approval}} = Loom.get(instance, context(), id)
    bad = put_in(context().actor.authority_ref, "revoked")

    assert {:error, :unavailable} =
             Loom.Code.Inspection.fetch(instance, bad, target, repositories)

    assert {:error, :unavailable} =
             Loom.Code.Inspection.fetch(
               instance,
               context(),
               %{target | step_id: "review-1"},
               repositories
             )

    {:ok, without_repository} = Loom.Code.Inspection.fetch(instance, context(), target)
    assert Enum.find(without_repository.panels, &(&1.id == "code-diff")).kind == :facts
    failed = step(run, "validate-1")

    {:ok, failed_report} =
      Loom.Code.Inspection.fetch(
        instance,
        context(),
        %{target | step_id: "validate-1", attempt_id: hd(failed.attempts).attempt_id},
        repositories
      )

    assert Enum.find(failed_report.panels, &(&1.id == "code-checks")).items
           |> hd()
           |> Map.fetch!(:status) == :failed

    failed_provenance = Enum.find(failed_report.panels, &(&1.id == "code-checks")).provenance
    assert failed_provenance.source_attempt_id == hd(failed.attempts).attempt_id
    assert failed_provenance.subject_digest != provenance.subject_digest
    assert failed_provenance.version == provenance.version
    assert failed_provenance.environment == provenance.environment
  end

  test "oversized recorded diffs are explicitly partial and remain bounded", fixture do
    instance = start(fixture, :large_artifact)

    {:ok, %{workflow_id: id}} =
      Loom.Code.submit(instance, context(), "large-artifact", "repo", "Create a large fixture",
        max_rounds: 1
      )

    run = await(instance, id, :waiting_for_approval)
    candidate = step(run, "candidate")

    target = %{
      workflow_id: id,
      step_id: "candidate",
      attempt_id: hd(candidate.attempts).attempt_id
    }

    {:ok, report} =
      Loom.Code.Inspection.fetch(instance, context(), target, %{"repo" => %{path: fixture.repo}})

    diff = Enum.find(report.panels, &(&1.id == "code-diff"))
    assert diff.kind == :diff
    assert diff.truncated
    assert byte_size(diff.text) <= 8192
    assert length(String.split(diff.text, "\n")) <= 200
  end

  defp start(fixture, mode) do
    start_supervised!(
      {Loom.Code,
       id: "code-#{System.unique_integer([:positive])}",
       storage: Loom.Code.TestStorage.storage(),
       authorization: %{module: Loom.Code.FixturePolicy, options: %{}},
       coding: %{
         repositories: %{
           "repo" => %{
             path: fixture.repo,
             evaluation_lockfiles: ["mix.lock"],
             evaluation_image_digest: "sha256:" <> String.duplicate("a", 64),
             checks: [{"sh", ["-c", "test \"$(cat value.txt)\" = good"]}]
           }
         },
         workspace_root: Path.join(fixture.root, "worktrees"),
         timeout_ms: 5000,
         agent: %{module: Loom.Code.FixtureAgent, options: %{owner: self(), mode: mode}}
       }}
    )
  end

  defp context,
    do: %{
      schema_version: 1,
      scope: %{application: "code", tenant: "fixture", resource: "repo"},
      actor: %{id: "user", authority_ref: "trusted"}
    }

  defp step(snapshot, id), do: Enum.find(snapshot.steps, &(&1.id == id))

  defp await(instance, id, status),
    do:
      poll(fn ->
        {:ok, snapshot} = Loom.get(instance, context(), id)
        if snapshot.status == status, do: snapshot
      end)

  defp await_step(instance, id, name, status),
    do:
      poll(fn ->
        {:ok, snapshot} = Loom.get(instance, context(), id)
        if step(snapshot, name).status == status, do: snapshot
      end)

  defp poll(fun, attempts \\ 500)
  defp poll(_, 0), do: flunk("workflow did not reach expected state")

  defp poll(fun, attempts) do
    case fun.() do
      nil ->
        Process.sleep(10)
        poll(fun, attempts - 1)

      result ->
        result
    end
  end

  defp git!(repo, args) do
    {output, 0} = System.cmd("git", args, cd: repo, stderr_to_stdout: true)
    String.trim(output)
  end
end
