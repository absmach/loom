# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Client.WorkerJournalTest do
  use ExUnit.Case, async: false
  alias Loom.Client.Worker.Journal

  setup do
    directory =
      Path.join(System.tmp_dir!(), "loom-journal-test-#{System.unique_integer([:positive])}")

    on_exit(fn -> File.rm_rf!(directory) end)

    %{
      opts: [
        journal: __MODULE__.Journal,
        name: :worker,
        client: %{url: "http://localhost:4100", token: "secret-never-stored"},
        directory: directory
      ]
    }
  end

  test "journal persists original execution identity and excludes credentials", %{opts: opts} do
    {:ok, pid} = Journal.start_link(opts)

    record = %{
      "identity" => %{"attempt_id" => "one", "claim_id" => "original"},
      "phase" => "executing"
    }

    :ok = Journal.put(pid, record)
    GenServer.stop(pid)
    {:ok, pid} = Journal.start_link(opts)
    assert Journal.records(pid) == [record]
    refute File.read!(Path.join(opts[:directory], "journal.json")) =~ "secret-never-stored"
    :ok = Journal.delete(pid, "one")
    assert Journal.records(pid) == []
    GenServer.stop(pid)
  end

  @tag capture_log: true
  test "an OS lock excludes another journal owner", %{opts: opts} do
    {:ok, pid} = Journal.start_link(opts)
    other = Keyword.put(opts, :journal, __MODULE__.Other)
    Process.flag(:trap_exit, true)
    assert {:error, _} = Journal.start_link(other)
    assert Process.alive?(pid)
    GenServer.stop(pid)
  end
end
