# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.Redactor do
  @behaviour Loom.Activity
  # Only this deterministic fixture's fixed output is admitted. Production hosts
  # own their content policy and must sanitize both text and metadata.
  @impl true
  def redact(%{text: text} = record, _) do
    safe = String.replace(text, "fixture-secret", "[REDACTED]")
    {:ok, %{record | text: safe}}
  end
end
