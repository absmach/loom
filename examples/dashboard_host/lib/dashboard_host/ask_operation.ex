# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.AskOperation do
  @moduledoc """
  Journaled agent fixture that asks a person before going on (Loom.Journal.ask/4):
  the run page lists the question and offers "Answer question".
  """
  @behaviour Loom.Operation

  @schema %{
    "type" => "object",
    "required" => ["approved"],
    "properties" => %{"approved" => %{"type" => "boolean"}}
  }

  @impl true
  def execute(envelope, options) do
    case Loom.Journal.ask(options, "approval", "Approve this refund of 120?",
           answer_schema: @schema
         ) do
      {:ok, answer} -> Loom.Operation.result(envelope, :completed, %{"answer" => answer})
      :timeout -> Loom.Operation.result(envelope, :completed, %{"answer" => "timeout"})
    end
  end
end
