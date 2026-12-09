# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.Operation do
  @behaviour Loom.Operation
  @impl true
  def execute(envelope, options) do
    input = envelope.input["workflow"]

    if input["mode"] != "stream" or envelope.operation != "fixture.draft" do
      Loom.Measurements.report(options, %{
        schema_version: 1,
        status: :not_applicable,
        counters: []
      })
    end

    if input["mode"] == "burst" and envelope.operation == "fixture.draft" do
      for n <- 1..80 do
        Loom.Activity.emit(options, %{
          schema_version: 1,
          kind: :log,
          level: :info,
          text: "burst #{n}"
        })
      end
    end

    if input["mode"] == "stream" and envelope.operation == "fixture.draft", do: stream(options)

    if input["mode"] in ["spans", "stream"] and envelope.operation == "fixture.draft",
      do: spans(options, envelope)

    if input["mode"] == "child_branch" and envelope.operation == "fixture.draft",
      do: child(envelope, "Synthetic grandchild · no LLM", "complete")

    Process.sleep(input["delay_ms"] || 0)

    result =
      case {envelope.operation, input["mode"]} do
        {"fixture.effect", "retryable"} ->
          if Map.has_key?(envelope, :retry_of) do
            if valid_retry?(envelope) do
              DashboardHost.EffectReceipts.start(envelope)

              DashboardHost.EffectReceipts.commit(envelope, %{
                "draft" => "Retried draft",
                "version" => "retry-v2"
              })
            else
              Loom.Operation.result(envelope, :uncertain, %{
                "reason" => "Retry fence could not be verified."
              })
            end
          else
            DashboardHost.EffectReceipts.start(envelope)
            DashboardHost.EffectReceipts.cancel(envelope)

            Loom.Operation.result(envelope, :uncertain, %{
              "reason" => "The original response was lost before a draft was committed."
            })
          end

        {"fixture.effect", "usage_late"} ->
          DashboardHost.EffectReceipts.start(envelope)

          DashboardHost.EffectReceipts.commit(envelope, %{
            "draft" => "Usage fixture draft",
            "version" => "usage-v1"
          })

        {"fixture.effect", "external"} ->
          DashboardHost.EffectReceipts.start(envelope)

          Loom.Operation.result(envelope, :uncertain, %{
            "reason" => "The external operation is still running."
          })

        {"fixture.effect", "uncertain"} ->
          DashboardHost.EffectReceipts.start(envelope)

          DashboardHost.EffectReceipts.commit(envelope, %{
            "draft" => "Recovered draft",
            "version" => "draft-v1"
          })

          Loom.Operation.result(envelope, :uncertain, %{
            "reason" => "The original response was lost."
          })

        {"fixture.draft", "fail"} ->
          Loom.Operation.result(envelope, :failed, %{
            "reason" => "The source document is missing a required section."
          })

        {"fixture.draft", _} ->
          Loom.Operation.result(envelope, :completed, %{
            "title" => input["title"] || "A draft",
            "draft" => "A clear first draft, ready for review.",
            "version" => "draft-v1"
          })

        {"fixture.review", _} ->
          Loom.Operation.result(envelope, :completed, %{
            "approved" => true,
            "checks" => ["structure", "completeness"],
            "candidate" => envelope.input["dependencies"]["draft"]
          })
      end

    result = evaluation(envelope, result)

    if input["mode"] == "usage_late" and envelope.operation == "fixture.effect",
      do: result,
      else: with_usage(envelope, result)
  end

  # Instrumented local fixture; no provider, tool process or billed call runs.
  defp spans(options, envelope) do
    {:ok, model} = Loom.Span.start(options, :model, "Synthetic model turn · no LLM")
    {:ok, first} = Loom.Span.start(options, :tool, "Synthetic source check", parent: model)
    Process.sleep(20)
    {:ok, second} = Loom.Span.start(options, :tool, "Synthetic reference check", parent: model)
    Process.sleep(20)
    {:ok, _} = Loom.Span.finish(options, first, :failed)
    Process.sleep(20)
    {:ok, _} = Loom.Span.finish(options, second)

    if envelope.instance_id == "dashboard-demo" do
      child(envelope, "Synthetic child · nested", "child_branch", Loom.Span.id(second))
      child(envelope, "Synthetic child · failed", "fail", Loom.Span.id(first))
    end

    {:ok, _} = Loom.Span.finish(options, model)
    # Missing final observation remains visible without fabricating a finish.
    {:ok, _} = Loom.Span.start(options, :model, "Synthetic missing finish · no LLM")
    :ok
  end

  # Manual sample lineage only. Each child is a separate real Loom run.
  defp child(envelope, title, mode, span_id \\ nil) do
    definition = Loom.Testing.fixture()
    definition = %{definition | name: title, steps: [hd(definition.steps)]}
    id = envelope.attempt_id <> "-" <> mode
    command = Loom.Workflow.submission(definition, id, id, %{"title" => title, "mode" => mode})

    parent = %{
      workflow_id: envelope.workflow_id,
      step_id: "draft",
      attempt_id: envelope.attempt_id
    }

    parent = if span_id, do: Map.put(parent, :span_id, span_id), else: parent
    context = %{DashboardHost.Demo.context() | scope: envelope.scope}
    {:ok, _} = Loom.submit_child(DashboardHost.Loom, context, command, parent)
  end

  defp evaluation(
         %{operation: "fixture.draft"} = envelope,
         %{outcome: :completed, output: %{"draft" => draft} = output} = result
       ) do
    evaluation = %{
      "content_present" => String.trim(draft) != "",
      "provenance" => provenance(envelope, draft, "Demo content check")
    }

    %{result | output: Map.put(output, "evaluation", evaluation)}
  end

  defp evaluation(
         %{operation: "fixture.review"} = envelope,
         %{outcome: :completed, output: %{"candidate" => %{"draft" => draft}} = output} = result
       ) do
    %{
      result
      | output: Map.put(output, "review_provenance", provenance(envelope, draft, "Demo reviewer"))
    }
  end

  defp evaluation(_, result), do: result

  defp provenance(envelope, draft, evaluator) do
    %{
      "evaluator" => evaluator,
      "version" => "1",
      "subject_label" => "Draft text SHA-256",
      "subject_digest" => :crypto.hash(:sha256, draft) |> Base.encode16(case: :lower),
      "source_attempt_id" => envelope.attempt_id,
      "recorded_at_unix_ms" => System.os_time(:millisecond),
      "environment" => [
        %{
          "kind" => "runtime",
          "name" => "Erlang/OTP",
          "version" => System.otp_release(),
          "source" => "observed"
        },
        %{
          "kind" => "runtime",
          "name" => "Elixir",
          "version" => System.version(),
          "source" => "observed"
        },
        %{
          "kind" => "dependency",
          "name" => "Loom Elixir SDK",
          "version" => to_string(Application.spec(:loom_elixir, :vsn)),
          "source" => "observed"
        },
        %{
          "kind" => "image",
          "name" => "Synthetic image · no container",
          "version" => "fixture-v1",
          "source" => "declared"
        }
      ]
    }
  end

  @impl true
  def inspect(envelope, _) do
    recovery_evidence(envelope) ||
      Loom.Operation.result(envelope, :uncertain, %{"reason" => "No host receipt is available."})
  end

  @impl true
  def cancel(envelope, _request, _options),
    do: with_usage(envelope, DashboardHost.EffectReceipts.cancel(envelope))

  # Explicit fixture accounting: local read-only calls cost zero; host effect
  # acceptance costs seven test microunits. No provider or currency is involved.
  def with_usage(%{budget: _} = envelope, %{outcome: outcome} = result)
      when outcome in [:completed, :failed, :cancelled, :safely_retryable] do
    if envelope.operation in ["fixture.draft", "fixture.review"] do
      Map.merge(result, %{usage_microunits: 0, receipt_ref: "fixture-free-usage"})
    else
      Map.put(result, :usage_microunits, 7)
    end
  end

  def with_usage(_, result), do: result

  # Only this deterministic fixture translates a durable cancellation fence into
  # retry-safe evidence: the original mutation cannot commit after this receipt.
  def recovery_evidence(envelope) do
    result = DashboardHost.EffectReceipts.lookup(envelope)

    result =
      if envelope.input["workflow"]["mode"] == "retryable" and
           envelope.generation == 1 and match?(%{outcome: :cancelled}, result),
         do: %{result | outcome: :safely_retryable},
         else: result

    with_usage(envelope, result)
  end

  defp valid_retry?(envelope) do
    proof = envelope.retry_of

    original =
      envelope
      |> Map.delete(:retry_of)
      |> Map.merge(Map.take(proof, [:attempt_id, :operation_id, :generation]))

    case DashboardHost.EffectReceipts.lookup(original) do
      %{outcome: :cancelled, receipt_ref: ref} -> ref == proof.receipt_ref
      _ -> false
    end
  end

  defp stream(options) do
    # Fixed process fixture, independent of Loom Code and any paid provider.
    script =
      "import signal,time\nsignal.signal(signal.SIGPIPE, signal.SIG_DFL)\nfor n in range(12):\n print('progress %02d fixture-secret' % n, flush=True)\n time.sleep(0.25)\n"

    executable =
      System.find_executable("python3") || raise "python3 is required for the stream fixture"

    port =
      Port.open({:spawn_executable, String.to_charlist(executable)}, [
        :binary,
        :exit_status,
        args: [~c"-c", String.to_charlist(script)]
      ])

    buffer =
      Loom.Activity.LineBuffer.new(fn line ->
        metadata = stream_metadata(line)

        if usage = get_in(metadata, ["execution", "usage"]) do
          counters =
            for {name, value} <- usage,
                name != "scope",
                do: %{name: name, unit: "tokens", value: value}

          Loom.Measurements.report(options, %{
            schema_version: 1,
            status: :reported,
            counters: counters
          })
        end

        Loom.Activity.emit(options, %{
          schema_version: 1,
          kind: :log,
          level: if(String.starts_with?(line, "progress 06"), do: :warning, else: :info),
          text: line,
          metadata: metadata
        })

        :ok
      end)

    try do
      collect(port, buffer)
    after
      try do
        Port.close(port)
      rescue
        ArgumentError -> :ok
      end
    end
  end

  defp stream_metadata(line) do
    detail =
      cond do
        String.starts_with?(line, "progress 00") ->
          %{"category" => "agent", "status" => "started"}

        String.starts_with?(line, "progress 02") ->
          %{"category" => "tool", "status" => "started"}

        String.starts_with?(line, "progress 06") ->
          %{"category" => "tool", "status" => "failed"}

        String.starts_with?(line, "progress 10") ->
          %{
            "category" => "model",
            "status" => "completed",
            "usage" => %{
              "scope" => "turn",
              "input_tokens" => 123,
              "cached_input_tokens" => 0,
              "cache_creation_input_tokens" => 7,
              "output_tokens" => 11
            }
          }

        String.starts_with?(line, "progress 11") ->
          %{"category" => "agent", "status" => "completed"}

        true ->
          nil
      end

    if detail do
      metadata = %{
        "provider" => "Local fixture",
        "model" => "Synthetic counts · no LLM",
        "stage" => "draft",
        "execution" => Map.put(detail, "schema_version", 1)
      }

      if detail["category"] == "model" do
        Map.put(metadata, "model_attribution", %{
          "schema_version" => 1,
          "scope" => "invocation",
          "models" => ["Synthetic drafter · no LLM", "Synthetic helper · no LLM"]
        })
      else
        metadata
      end
    else
      %{}
    end
  end

  defp collect(port, buffer) do
    receive do
      {^port, {:data, bytes}} -> collect(port, Loom.Activity.LineBuffer.push(buffer, bytes))
      {^port, {:exit_status, 0}} -> Loom.Activity.LineBuffer.finish(buffer)
      {^port, {:exit_status, status}} -> raise "stream fixture exited: #{status}"
    after
      5000 -> raise "stream fixture timed out"
    end
  end
end
