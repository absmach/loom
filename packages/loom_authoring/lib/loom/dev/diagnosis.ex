# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dev.Diagnosis do
  @moduledoc "Read-only explanations grounded in the authorized run snapshot."
  def explain(snapshot) do
    %{
      schema_version: 1,
      workflow_id: snapshot["workflow_id"],
      revision: snapshot["revision"],
      status: snapshot["status"],
      continuation: snapshot["continuation"],
      budget: snapshot["budget"],
      steps:
        Enum.map(snapshot["steps"] || [], fn step ->
          %{
            step_id: step["id"],
            status: step["status"],
            gate: step["gate"],
            attempts:
              Enum.map(step["attempts"] || [], fn attempt ->
                %{
                  attempt_id: attempt["attempt_id"],
                  status: attempt["status"],
                  evidence: %{
                    operation: "attempt",
                    arguments: %{
                      path: %{
                        run: snapshot["workflow_id"],
                        step: step["id"],
                        attempt: attempt["attempt_id"]
                      }
                    }
                  }
                }
              end)
          }
        end),
      guidance:
        "Inspect exact attempt evidence and the current continuation before acting. Preserve command IDs and reviewed revisions. Unknown effects require reconciliation; never infer completion or retry permission from this explanation.",
      actions_performed: []
    }
  end
end
