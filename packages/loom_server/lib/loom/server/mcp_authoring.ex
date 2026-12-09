# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.MCP.Authoring do
  @moduledoc """
  MCP tools with which an agent writes a workflow, deploys it and runs it, on a server
  that takes deployments (`Loom.Server.Deployments`).

  - `loom_workflow_guide`: how a definition is written, with an example, and the
    operations there are
  - `loom_run_workflow`: start any version by name, such as one just deployed: many
    MCP clients read the list of tools only once
  - `loom_deploy_workflow` and `loom_retire_workflow`: operator credentials only
  """
  alias Loom.Server.{Access, Deployments}

  @example %{
    "schema_version" => 1,
    "name" => "research",
    "definition_version" => "1",
    "policy_version" => "1",
    "description" => "Research a question and write a report.",
    "input_schema" => %{
      "type" => "object",
      "properties" => %{"question" => %{"type" => "string"}},
      "required" => ["question"]
    },
    "limits" => %{
      "max_steps" => 10,
      "max_attempts" => 3,
      "max_duration_ms" => 3_600_000,
      "max_output_bytes" => 65_536,
      "max_cost_microunits" => 0
    },
    "steps" => [
      %{
        "id" => "search",
        "kind" => "operation",
        "operation" => "agent.search",
        "operation_version" => "1",
        "dependencies" => [],
        "input" => %{"depth" => 2}
      },
      %{
        "id" => "approve",
        "kind" => "gate",
        "dependencies" => ["search"],
        "policy" => "person-approves"
      },
      %{
        "id" => "write",
        "kind" => "operation",
        "operation" => "agent.write",
        "operation_version" => "1",
        "dependencies" => ["search", "approve"],
        "input" => %{}
      }
    ]
  }

  @guide """
  A workflow is a JSON definition of steps that run durably: after a crash it goes on \
  where it was. `example` shows one.

  - Steps run as soon as their `dependencies` have completed, in parallel where they can.
  - A step of kind `operation` is done by a worker that serves that operation, or by the \
  server. It receives {"workflow": the run's input, "step": the step's own input, \
  "dependencies": {step id: output}}.
  - Use the `operations` listed here. You may name a new one, but its steps wait until a \
  worker serves it.
  - Other kinds: gate (a person approves), wait (a signal), sleep, loop, child, map.
  - Set `input_schema` and `description`: they describe the workflow to whoever runs it.
  - A deployed version never changes. To change a workflow, raise `definition_version`.

  Call loom_deploy_workflow with dry_run first; it lists every mistake. Then deploy, and \
  start it with loom_run_workflow. Call this tool with schema true for the JSON Schema of \
  a definition.
  """

  @names ~w(loom_workflow_guide loom_run_workflow loom_deploy_workflow loom_retire_workflow)

  @doc "The tools of a credential; none on a server that takes no deployments."
  def tools(%{deployments: true}, principal),
    do: Enum.filter(definitions(), &(&1.name not in restricted() or operator?(principal)))

  def tools(_, _), do: []

  def tool?(%{deployments: true}, name), do: name in @names
  def tool?(_, _), do: false

  defp restricted, do: ~w(loom_deploy_workflow loom_retire_workflow)
  defp operator?(principal), do: Access.allowed?(principal, :deploy)

  @doc "The example definition of the guide."
  def example, do: @example

  @doc "Call a tool: `{:ok, value}`, `{:error, detail}`, or `{:run, key, input}` to start a run."
  def call(config, principal, "loom_workflow_guide", args) do
    with {:ok, %{entries: operations}} <-
           Loom.Authoring.catalogue(config.instance, principal.context) do
      guide = %{
        guide: @guide,
        example: @example,
        operations:
          Enum.map(operations, &Map.take(&1, [:operation, :version, :effect, :contract]))
      }

      {:ok,
       if(args["schema"] == true,
         do: Map.put(guide, :schema, Loom.Authoring.schema()),
         else: guide
       )}
    end
  end

  def call(_, _, "loom_run_workflow", %{"workflow" => name, "version" => version} = args),
    do: {:run, {name, version}, Map.get(args, "input", %{})}

  def call(config, principal, "loom_deploy_workflow", %{"definition" => definition} = args) do
    with :ok <- Access.check(principal, :deploy) do
      body =
        Map.put(Map.take(args, ["operations", "dry_run"]), "workflows", [definition])

      Deployments.deploy(config, principal, body)
    end
  end

  def call(config, principal, "loom_retire_workflow", %{"workflow" => n, "version" => v}) do
    with :ok <- Access.check(principal, :retire),
         do: Deployments.retire(config, principal, %{"workflows" => [[n, v]]})
  end

  def call(_, _, _, _), do: {:error, %{code: :invalid_request}}

  defp definitions do
    text = %{"type" => "string", "minLength" => 1, "maxLength" => 256}

    object = fn properties, required ->
      %{
        "type" => "object",
        "properties" => properties,
        "required" => required,
        "additionalProperties" => false
      }
    end

    [
      %{
        name: "loom_workflow_guide",
        title: "How to write a Loom workflow",
        description:
          "How to write a workflow definition, with an example and the operations its steps can use. " <>
            "Read it before loom_deploy_workflow.",
        inputSchema: object.(%{"schema" => %{"type" => "boolean"}}, []),
        annotations: %{readOnlyHint: true}
      },
      %{
        name: "loom_run_workflow",
        title: "Run a Loom workflow",
        description:
          "Start a run of any deployed workflow version and wait up to 20 seconds for its output. " <>
            "Use it for a workflow that is not in your list of tools yet.",
        inputSchema:
          object.(
            %{"workflow" => text, "version" => text, "input" => %{"type" => "object"}},
            ["workflow", "version"]
          ),
        annotations: %{readOnlyHint: false, openWorldHint: true}
      },
      %{
        name: "loom_deploy_workflow",
        title: "Deploy a Loom workflow",
        description:
          "Deploy a new workflow version to this server. A refusal changes nothing and lists every problem. " <>
            "dry_run only checks. A deployed version never changes: raise definition_version instead.",
        inputSchema:
          object.(
            %{
              "definition" => %{"type" => "object"},
              "operations" => %{
                "type" => "object",
                "description" =>
                  ~s(Settings of new operations by "name@version", such as {"agent.ask@1": {"effect": "billable", "description": "Answers a question."}}; input_schema and output_schema describe what it takes and returns.)
              },
              "dry_run" => %{"type" => "boolean"}
            },
            ["definition"]
          ),
        annotations: %{readOnlyHint: false, destructiveHint: false, idempotentHint: true}
      },
      %{
        name: "loom_retire_workflow",
        title: "Retire a Loom workflow",
        description: "Stop new runs of a deployed workflow version. Its runs go on.",
        inputSchema: object.(%{"workflow" => text, "version" => text}, ["workflow", "version"]),
        annotations: %{readOnlyHint: false, destructiveHint: true, idempotentHint: true}
      }
    ]
  end
end
