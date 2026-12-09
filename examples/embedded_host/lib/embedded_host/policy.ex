# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule EmbeddedHost.Policy do
  @moduledoc "Demo-only policy. Real hosts resolve current authority and verify their own receipts."
  @behaviour Loom.Authorization

  @impl true
  def authorize(
        action,
        %{scope: %{application: "embedded-host"}, actor: %{authority_ref: "fixture-grant"}},
        resource,
        _
      ) do
    case {action, resource} do
      {:gate_decision, %{command: %{receipt_ref: "fixture-receipt"}}} -> :allow
      {:gate_decision, _} -> :deny
      _ -> :allow
    end
  end

  def authorize(_, _, _, _), do: :deny
end
