# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule InspectionQualification.Policy do
  def authorize(:gate_decision, _, %{command: %{decision: :reject}}, %{policy: table}),
    do:
      if(:ets.lookup(table, :allow_rejection) == [{:allow_rejection, true}],
        do: :allow,
        else: :deny
      )

  def authorize(:gate_decision, _, _, _), do: :deny

  def authorize(:read, _, _, %{policy: table}) do
    if :ets.lookup(table, :deny_read) == [], do: :allow, else: :deny
  end

  def authorize(_, _, _, _), do: :allow
end

defmodule InspectionQualification.Agent do
  def execute(:plan, request, options), do: Loom.Code.CLIAgent.execute(:plan, request, options)

  def execute(:code, request, _) do
    text =
      if Map.has_key?(request.state, "feedback"),
        do: "reviewed\n<script>fixture</script>\n",
        else: "reviewed \n<script>fixture</script>\n"

    File.write!(Path.join(request.worktree, "value.txt"), text)
    {:ok, %{}}
  end

  def execute(:review, request, _),
    do:
      {:ok,
       %{
         "approved" => request.state["validation"]["passed"],
         "feedback" => "Reviewed <b>source</b>"
       }}
end

defmodule InspectionQualification.Redactor do
  # This executable emits fixed fixture records only.
  def redact(record, _), do: {:ok, record}
end

defmodule InspectionQualification.Draft do
  def execute(envelope, _),
    do:
      Loom.Operation.result(envelope, :completed, %{
        "draft" => "A non-coding <script>draft</script>"
      })
end

defmodule InspectionQualification.Host do
  def download(%{allow_artifacts: true, kind: :code} = access, target),
    do: Loom.Code.Artifacts.patch(access.instance, access.context, target, access.repositories)

  def download(_, _), do: {:error, :forbidden}

  def artifact_links(access, target) do
    with {:ok, patch} <- download(access, target) do
      {:ok,
       [
         %{
           label: "Candidate patch",
           path:
             "/artifacts/#{target.workflow_id}/#{target.step_id}/#{target.attempt_id}/candidate.patch",
           byte_size: patch.byte_size,
           sha256: patch.sha256
         }
       ]}
    end
  end

  def attempt_inspection(%{allow_artifacts: false}, _), do: {:error, :forbidden}

  def attempt_inspection(%{kind: :code} = access, target),
    do: Loom.Code.Inspection.fetch(access.instance, access.context, target, access.repositories)

  def attempt_inspection(access, target) do
    with {:ok, evidence} <-
           Loom.attempt(
             access.instance,
             access.context,
             target.workflow_id,
             target.step_id,
             target.attempt_id
           ) do
      {:ok,
       %{
         schema_version: 1,
         target: target,
         panels: [
           %{
             id: "draft",
             title: "Draft",
             kind: :text,
             text: evidence.output["draft"],
             truncated: false
           },
           %{
             id: "evaluation",
             title: "Evaluation",
             kind: :checks,
             items: [%{label: "Editorial quality", status: :unknown, detail: "Not evaluated"}]
           }
         ]
       }}
    end
  end
end

defmodule InspectionQualification do
  require Phoenix.LiveViewTest

  def run(root, provider) do
    File.mkdir_p!(root)
    repo = Path.join(root, "repository")
    File.mkdir!(repo)
    git(repo, ["init", "-b", "main"])
    git(repo, ["config", "user.name", "Inspection fixture"])
    git(repo, ["config", "user.email", "fixture@localhost"])
    File.write!(Path.join(repo, "value.txt"), "initial\n")
    File.write!(Path.join(repo, "mix.lock"), "%{}\n")
    File.write!(Path.join(repo, ".gitattributes"), "value.txt diff=fixture\n")
    git(repo, ["add", "."])
    git(repo, ["commit", "-m", "Initial fixture"])
    base = git(repo, ["rev-parse", "HEAD"])
    marker = Path.join(root, "unexpected-diff-helper")
    helper = Path.join(root, "diff-helper.sh")
    File.write!(helper, "#!/bin/sh\ntouch '#{marker}'\n")
    File.chmod!(helper, 0o700)
    git(repo, ["config", "diff.external", helper])
    git(repo, ["config", "diff.fixture.textconv", helper])
    policy = :ets.new(:inspection_policy, [:public])

    context = %{
      schema_version: 1,
      scope: %{application: "inspection", tenant: "fixture", resource: "repo"},
      actor: %{id: "operator", authority_ref: "fixture"}
    }

    authorization = %{module: InspectionQualification.Policy, options: %{policy: policy}}
    cli = Path.join(root, "#{provider}-fixture")

    codex_script = """
    #!/usr/bin/env python3
    import json
    print(json.dumps({"type":"item.completed","item":{"type":"agent_message","text":json.dumps({"plan":"Update value.txt"})}}))
    print(json.dumps({"type":"turn.completed","usage":{"input_tokens":123,"cached_input_tokens":0,"output_tokens":11,"secret":"PRIVATE"}}))
    """

    claude_script = """
    #!/usr/bin/env python3
    import json
    print(json.dumps({"type":"system","subtype":"init"}))
    print(json.dumps({"type":"result","subtype":"success","result":json.dumps({"plan":"Update value.txt"}),"usage":{"input_tokens":999999},"modelUsage":{"fixture-main":{"inputTokens":100,"cacheReadInputTokens":0,"cacheCreationInputTokens":10,"outputTokens":8},"fixture-helper":{"inputTokens":10,"cacheReadInputTokens":0,"cacheCreationInputTokens":3,"outputTokens":3}}}))
    """

    opencode_script = """
    #!/usr/bin/env python3
    import json
    print(json.dumps({"type":"step_start","sessionID":"PRIVATE"}))
    print(json.dumps({"type":"text","part":{"text":json.dumps({"plan":"Update value.txt"})}}))
    print(json.dumps({"type":"step_finish","sessionID":"PRIVATE","part":{"type":"step-finish","reason":"stop","cost":999999,"tokens":{"input":100,"output":11,"reasoning":2,"cache":{"read":16,"write":7}}}}))
    """

    File.write!(
      cli,
      %{codex: codex_script, claude: claude_script, opencode: opencode_script}[provider]
    )

    File.chmod!(cli, 0o700)

    {:ok, code} =
      Loom.Code.start_link(
        id: "code-inspection-#{provider}",
        storage: :persistent_term.get(:inspection_storage, :ets),
        authorization: authorization,
        activity: %{module: InspectionQualification.Redactor, options: %{}},
        coding: %{
          repositories: %{
            "repo" => %{
              path: repo,
              checks: [{"git", ["diff", "--check"]}],
              evaluation_lockfiles: ["mix.lock"],
              evaluation_image_digest: "sha256:" <> String.duplicate("a", 64)
            }
          },
          workspace_root: Path.join(root, "worktrees"),
          timeout_ms: 5000,
          agent: %{
            module: InspectionQualification.Agent,
            options: %{provider: provider, command: cli, model: "local fixture"}
          }
        }
      )

    {:ok, %{workflow_id: id}} =
      Loom.Code.submit(code, context, "code", "repo", "Update the fixture", max_rounds: 2)

    {:ok, waiting} = Loom.Testing.await_status(code, context, id, :waiting_for_approval)
    plan = Enum.find(waiting.steps, &(&1.id == "plan"))
    {:ok, activity} = Loom.activity(code, context, id, "plan", hd(plan.attempts).attempt_id)

    html =
      Phoenix.LiveViewTest.render_component(&Loom.Dashboard.ModelActivity.panel/1,
        activity: %{entries: activity.entries, page: activity, paused: false, gap: false}
      )

    true = String.contains?(html, "local fixture")
    true = String.contains?(html, ">123</td>")
    true = String.contains?(html, "Agent · Completed")
    false = String.contains?(html, "PRIVATE")
    {:ok, evidence} = Loom.attempt(code, context, id, "plan", hd(plan.attempts).attempt_id)

    if provider == :opencode do
      :unknown = evidence.measurements.status
      true = String.contains?(html, "· step")
      true = String.contains?(html, "may omit other calls and subagents")
      true = String.contains?(html, ">16</td>")
      true = String.contains?(html, ">7</td>")
      true = String.contains?(html, ">2</td>")
      false = String.contains?(html, "999999")
    else
      :reported = evidence.measurements.status
    end

    File.write!(Path.join(root, "model-activity.html"), html)

    if provider == :claude do
      true = String.contains?(html, "fixture-helper, fixture-main · invocation")
      true = String.contains?(html, "Reported models")

      true =
        Enum.any?(
          evidence.measurements.counters,
          &(&1.name == "cache_creation_input_tokens" and &1.value == 13)
        )

      false = String.contains?(html, "999999")
      true = String.contains?(html, ">13</td>")
    end

    {:ok, %{metrics: [metric]}} =
      Loom.measurements(code, context, id, [%{name: "input_tokens", unit: "tokens"}])

    if provider == :opencode do
      %{reported_value: :null, total_value: :null, unknown_count: 5} = metric
    else
      %{reported_value: 123, total_value: :null, unknown_count: 4} = metric
    end

    html =
      Phoenix.LiveViewTest.render_component(&Loom.Dashboard.TokenUsage.attempt/1,
        report: evidence.measurements
      )

    if provider == :opencode do
      true = String.contains?(html, "Unknown — no usable absolute token report")
    else
      true = String.contains?(html, "123")
    end

    true = String.contains?(html, "survives activity pruning")
    candidate = Enum.find(waiting.steps, &(&1.id == "candidate"))

    target = %{
      workflow_id: id,
      step_id: "candidate",
      attempt_id: hd(candidate.attempts).attempt_id
    }

    access = %{
      kind: :code,
      instance: code,
      context: context,
      repositories: %{"repo" => %{path: repo}},
      allow_artifacts: true
    }

    report = Loom.Dashboard.Inspection.load(InspectionQualification.Host, access, target)
    false = report.error
    validation = Enum.find(waiting.steps, &(&1.id == "validate-2"))
    provenance = Enum.find(report.report.panels, &(&1.id == "code-checks")).provenance
    true = provenance.source_attempt_id == hd(validation.attempts).attempt_id
    true = provenance.subject_digest == candidate.output["tree"]
    true = provenance.source_attempt_id != target.attempt_id

    true =
      Enum.any?(provenance.environment, &(&1["name"] == "Git" and &1["source"] == "observed"))

    true = Enum.any?(provenance.environment, &(&1["name"] == "Loom Code"))
    lock = Enum.find(provenance.environment, &(&1["name"] == "Candidate lockfile: mix.lock"))

    true =
      lock["version"] ==
        "git-sha1:" <> git(repo, ["rev-parse", provenance.subject_digest <> ":mix.lock"])

    image = Enum.find(provenance.environment, &(&1["kind"] == "image"))
    "declared" = image["source"]
    true = image["version"] == "sha256:" <> String.duplicate("a", 64)

    failed = Enum.find(waiting.steps, &(&1.id == "validate-1"))

    comparison =
      Loom.Dashboard.EvaluationComparison.load(
        InspectionQualification.Host,
        access,
        report.report,
        %{"compare_step" => failed.id, "compare_attempt" => hd(failed.attempts).attempt_id}
      )

    false = comparison.error
    [%{environment: "Recorded environment matches · partial inventory"}] = comparison.panels

    [%{relation: "Different candidate · same evaluator", rows: [%{change: "Improved"}]}] =
      comparison.panels

    html =
      Phoenix.LiveViewTest.render_component(&Loom.Dashboard.EvaluationComparison.panel/1,
        report: report.report,
        run: waiting,
        comparison: comparison
      )

    true = String.contains?(html, "Improved")
    true = String.contains?(html, "Failed")
    true = String.contains?(html, "Passed")
    true = String.contains?(html, failed.id)

    carried =
      Loom.Dashboard.EvaluationComparison.load(
        InspectionQualification.Host,
        access,
        report.report,
        %{
          "compare_step" => validation.id,
          "compare_attempt" => hd(validation.attempts).attempt_id
        }
      )

    [%{relation: "Same recorded evaluation"}] = carried.panels

    true =
      Enum.any?(
        report.report.panels,
        &(&1.kind == :diff and String.contains?(&1.text, "+reviewed"))
      )

    false = File.exists?(marker)

    {:ok, patch} = InspectionQualification.Host.download(access, target)
    artifact = Loom.Dashboard.Artifacts.list(InspectionQualification.Host, access, target)
    false = artifact.error
    [entry] = artifact.entries
    true = entry.byte_size == byte_size(patch.bytes)
    true = entry.sha256 == Base.encode16(:crypto.hash(:sha256, patch.bytes), case: :lower)

    artifact_html =
      Phoenix.LiveViewTest.render_component(&Loom.Dashboard.Components.artifact_links/1,
        artifacts: artifact
      )

    true = String.contains?(artifact_html, "Candidate patch")
    true = String.contains?(artifact_html, "File details")
    true = String.contains?(artifact_html, patch.sha256)
    patch_path = Path.join(root, "candidate.patch")
    File.write!(patch_path, patch.bytes)

    File.write!(
      Path.join(root, "candidate-patch.json"),
      :json.encode(%{
        base: base,
        tree: candidate.output["tree"],
        sha256: patch.sha256,
        byte_size: patch.byte_size
      })
      |> IO.iodata_to_binary()
    )

    destination = Path.join(root, "apply-fixture")
    git(repo, ["clone", "--quiet", "--no-hardlinks", repo, destination])
    git(destination, ["apply", "--index", "--binary", patch_path])
    true = git(destination, ["write-tree"]) == candidate.output["tree"]

    html =
      Phoenix.LiveViewTest.render_component(&Loom.Dashboard.Inspection.panel/1,
        inspection: report
      )

    true = String.contains?(html, candidate.output["commit"])
    true = String.contains?(html, "Passed")
    true = String.contains?(html, "Loom Code validation")
    true = String.contains?(html, "Evaluation details")
    true = String.contains?(html, "Evaluation environment")
    true = String.contains?(html, "Candidate lockfile: mix.lock")
    true = String.contains?(html, "Execution image (configured)")
    true = String.contains?(html, "Declared")
    true = String.contains?(html, "Observed")
    true = String.contains?(html, "&lt;script&gt;")
    false = String.contains?(html, "<script>")
    File.write!(Path.join(root, "worktrees/#{id}/value.txt"), "unreviewed worktree change")
    ^report = Loom.Dashboard.Inspection.load(InspectionQualification.Host, access, target)
    {:ok, ^patch} = InspectionQualification.Host.download(access, target)
    ^base = git(repo, ["rev-parse", "HEAD"])
    {:ok, unchanged} = Loom.get(code, context, id)

    true =
      Map.take(unchanged, [:status, :revision, :steps]) ==
        Map.take(waiting, [:status, :revision, :steps])

    "" = git(repo, ["for-each-ref", "--format=%(refname)", "refs/heads/loom-code/"])

    %{error: true, report: nil} =
      Loom.Dashboard.Inspection.load(
        InspectionQualification.Host,
        %{access | allow_artifacts: false},
        target
      )

    :ets.insert(policy, {:deny_read, true})

    {:error, :unavailable} = InspectionQualification.Host.download(access, target)

    %{error: true, entries: []} =
      Loom.Dashboard.Artifacts.list(InspectionQualification.Host, access, target)

    %{error: true, report: nil} =
      Loom.Dashboard.Inspection.load(InspectionQualification.Host, access, target)

    :ets.delete(policy, :deny_read)

    denied = %{access | allow_artifacts: false}
    {:error, :forbidden} = InspectionQualification.Host.download(denied, target)

    %{error: true, entries: []} =
      Loom.Dashboard.Artifacts.list(InspectionQualification.Host, denied, target)

    approval = Enum.find(waiting.steps, &(&1.id == "approval"))

    [%{step: "candidate", attempt: candidate_attempt}] =
      Loom.Dashboard.Approvals.evidence_links(waiting, approval)

    true = candidate_attempt == target.attempt_id
    params = %{"approval_after" => 0, "decision" => ""}
    {:ok, %{page: %{events: []}}} = Loom.Dashboard.Approvals.load(access, waiting, params)
    # An explicit fixture rejection creates history without publishing a branch.
    :ets.insert(policy, {:allow_rejection, true})

    {:ok, rejection} =
      Loom.Workflow.decision(waiting, "approval", "fixture-rejection", :reject, "fixture")

    {:ok, _} = Loom.decide_gate(code, context, rejection)
    {:ok, rejected} = Loom.Testing.await_status(code, context, id, :rejected)

    {:ok, %{events: [decision]}} =
      Loom.events(code, context, id, types: ["workflow_gate_decided"])

    params = %{params | "decision" => to_string(decision.sequence)}
    {:ok, history} = Loom.Dashboard.Approvals.load(access, rejected, params)

    html =
      Phoenix.LiveViewTest.render_component(&Loom.Dashboard.Approvals.panel/1,
        state: history,
        run: rejected,
        params: params,
        base: "/loom"
      )

    true = String.contains?(html, "Rejected · approval")
    true = String.contains?(html, rejection.candidate_digest)
    true = String.contains?(html, "Historical record")
    {:ok, ^rejected} = Loom.get(code, context, id)
    "" = git(repo, ["for-each-ref", "--format=%(refname)", "refs/heads/loom-code/"])

    {:ok, noncoding} =
      Loom.start_link(
        id: "noncoding-inspection-#{provider}",
        storage: :persistent_term.get(:inspection_storage, :ets),
        authorization: authorization,
        operations: %{
          {"draft", "1"} => %{
            module: InspectionQualification.Draft,
            options: %{},
            effect: :read_only
          }
        }
      )

    definition =
      Loom.Workflow.new("Non-coding draft",
        definition_version: "1",
        policy_version: "1",
        limits: Loom.Testing.fixture().limits
      )
      |> Loom.Workflow.operation("draft", "draft", "1")

    {:ok, %{workflow_id: draft_id}} =
      Loom.submit(noncoding, context, Loom.Workflow.submission(definition, "draft", "draft", %{}))

    {:ok, %{steps: [step]}} = Loom.Testing.await_status(noncoding, context, draft_id, :completed)
    target = %{workflow_id: draft_id, step_id: "draft", attempt_id: hd(step.attempts).attempt_id}

    result =
      Loom.Dashboard.Inspection.load(
        InspectionQualification.Host,
        %{access | kind: :draft, instance: noncoding},
        target
      )

    false = result.error

    html =
      Phoenix.LiveViewTest.render_component(&Loom.Dashboard.Inspection.panel/1,
        inspection: result
      )

    true = String.contains?(html, "Unknown")
    true = String.contains?(html, "Unknown — evaluator version")
    true = String.contains?(html, "&lt;script&gt;")
    false = String.contains?(html, "<script>")
    Supervisor.stop(noncoding)
    Supervisor.stop(code)

    IO.puts(
      "PASS #{provider} coding and non-coding evidence through shared dashboard contract; no publication, live providers or diff helpers"
    )
  end

  defp git(repo, args) do
    {text, 0} = System.cmd("git", args, cd: repo, stderr_to_stdout: true)
    String.trim(text)
  end
end

[root] = System.argv()

pool =
  if System.get_env("LOOM_PG_CODE_TEST") == "1" do
    config = %{
      host: "127.0.0.1",
      port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
      database: "loom_pg6_code_inspection",
      username: "loom_runtime",
      password: System.fetch_env!("LOOM_PG_TEST_RUNTIME_PASSWORD"),
      tls: :local
    }

    {:ok, pool} = Loom.Postgres.start_pool(:inspection_pool, config)
    :persistent_term.put(:inspection_storage, {:postgres, pool})
    pool
  end

for provider <- [:codex, :claude, :opencode],
    do: InspectionQualification.run(Path.join(root, to_string(provider)), provider)

if pool do
  false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))
  :ok = Loom.Postgres.stop_pool(pool)
  IO.puts("PostgreSQL coding and non-coding inspection passed with Mnesia stopped")
end
