# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Client.Worker.RuntimeStepTest do
  use ExUnit.Case, async: true
  alias Loom.Client.Worker.Runtime

  # Answers a step's journal requests as Loom does: a commit gets the result as
  # recorded (string keys), or nothing from a server before 0.5.
  defmodule Session do
    use GenServer
    def init(commit), do: {:ok, commit}

    def handle_call({:usage, :journal_begin, _}, _, commit),
      do: {:reply, {:ok, %{"state" => "new"}}, commit}

    def handle_call({:usage, :journal_commit, fields}, _, commit),
      do: {:reply, {:ok, commit.(fields)}, commit}
  end

  defp step(commit, fun) do
    {:ok, session} = GenServer.start_link(Session, commit)
    Runtime.step(%{session: session}, "plan", "read_only", %{}, fun)
  end

  test "the first run returns the result as Loom recorded it, as a replay will" do
    echo = fn %{"outcome" => o, "result" => r} ->
      %{"state" => o, "result" => r |> Jason.encode!() |> Jason.decode!()}
    end

    assert {:ok, %{"status" => "ok"}} = step(echo, fn -> {:ok, %{status: :ok}} end)
    assert {:error, %{"code" => 1}} = step(echo, fn -> {:error, %{code: 1}} end)
  end

  test "a server before 0.5 sends no result back: the value given is returned" do
    assert {:ok, %{status: :ok}} =
             step(fn _ -> %{"state" => "completed"} end, fn -> {:ok, %{status: :ok}} end)
  end
end
