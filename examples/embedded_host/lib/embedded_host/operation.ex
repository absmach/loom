# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule EmbeddedHost.Operation do
  @moduledoc "Deterministic host operations: no repository, model, shell or paid provider."
  @behaviour Loom.Operation

  @impl true
  def execute(%{operation: "fixture.draft"} = envelope, _) do
    Loom.Operation.result(envelope, :completed, %{"draft" => "draft-v1"})
  end

  def execute(%{operation: "fixture.review"} = envelope, _) do
    candidate = envelope.input["dependencies"]["draft"]
    Loom.Operation.result(envelope, :completed, %{"approved" => true, "candidate" => candidate})
  end
end
