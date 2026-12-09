# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.Policy do
  @moduledoc "Verifies effect receipts, then delegates current authority to the host."
  @behaviour Loom.Authorization

  @impl true
  def authorize(:submit, context, command, options) do
    if canonical?(command) and allowed_repository?(context, command.input, options),
      do: host(:submit, context, command, options),
      else: :deny
  end

  def authorize(:execute, context, envelope, options) do
    if allowed_repository?(context, envelope.input["workflow"], options),
      do: host(:execute, context, envelope, options),
      else: :deny
  end

  def authorize(:complete, context, %{result: result} = resource, options) do
    envelope = Map.delete(resource, :result)

    if Loom.Code.Receipt.valid?(envelope, result, options.receipt_key),
      do: host(:complete, context, resource, options),
      else: :deny
  end

  def authorize(
        :repair,
        context,
        %{evidence: %{envelope: envelope, result: result}} = resource,
        options
      ) do
    if envelope.operation == "code.review" and
         Loom.Code.Receipt.valid?(envelope, result, options.receipt_key) and
         allowed_repository?(context, envelope.input["workflow"], options),
       do: host(:repair, context, resource, options),
       else: :deny
  end

  def authorize(action, context, resource, options), do: host(action, context, resource, options)

  # A caller cannot remove the approval gate by submitting a hand-built graph
  # directly through Loom.submit/3 using this product's operation registry.
  defp canonical?(%{definition: definition, input: input}) do
    duration = definition.limits.max_duration_ms
    rounds = div(length(definition.steps) - 5, 3)

    rounds in 1..5 and duration in 1..3_600_000 and
      definition == Loom.Code.Workflow.definition(max_rounds: rounds, max_duration_ms: duration) and
      Enum.sort(Map.keys(input)) == ["objective", "repository"]
  end

  defp allowed_repository?(
         context,
         %{"repository" => repository, "objective" => objective},
         options
       ) do
    repository in options.repositories and context.scope.resource == repository and
      is_binary(objective) and byte_size(objective) in 1..8192
  end

  defp allowed_repository?(_, _, _), do: false

  defp host(action, context, resource, %{host: %{module: module, options: options}}) do
    module.authorize(action, context, resource, options)
  end
end
