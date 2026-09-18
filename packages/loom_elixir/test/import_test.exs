defmodule Loom.ImportTest do
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, %{actor: %{authority_ref: "grant"}}, _, _), do: :allow
    def authorize(_, _, _, _), do: :deny
  end

  defmodule Operation do
    @behaviour Loom.Operation
    def execute(envelope, %{owner: owner}) do
      send(owner, {:operation, envelope.operation})
      Loom.Operation.result(envelope, :completed, %{"answer" => 7})
    end
  end

  test "import preserves an actual SDK workflow's approved candidate and command receipts" do
    previous = Application.get_env(:mnesia, :dir)
    dir = Path.join(System.tmp_dir!(), "loom-sdk-import-#{System.unique_integer([:positive])}")
    Application.put_env(:mnesia, :dir, String.to_charlist(dir))
    scope = %{application: "fixture", tenant: "tenant", resource: "resource"}
    context = %{schema_version: 1, scope: scope, actor: %{id: "host", authority_ref: "grant"}}
    entry = %{module: Operation, options: %{owner: self()}, effect: :read_only}

    options = %{
      id: "sdk-import",
      storage: :ets,
      authorization: %{module: Policy, options: %{}},
      operations: %{{"fixture.draft", "1"} => entry, {"fixture.review", "1"} => entry}
    }

    try do
      source = start_supervised!({Loom, options})
      command = Loom.Workflow.submission(Loom.Testing.fixture(), "submit", "host-run", %{})
      {:ok, %{workflow_id: id}} = Loom.submit(source, context, command)
      {:ok, waiting} = Loom.Testing.await_status(source, context, id, :waiting_for_approval)

      {:ok, decision} =
        Loom.Workflow.decision(waiting, "accept", "approve", :approve, "host-receipt")

      {:ok, accepted} = Loom.decide_gate(source, context, decision)
      {:ok, completed} = Loom.Testing.await_status(source, context, id, :completed)
      assert_receive {:operation, "fixture.draft"}
      assert_receive {:operation, "fixture.review"}

      # Build an exact standalone-table fixture from real engine-produced records.
      # Private store access is fixture construction, not a supported host API.
      store = :loom_instance.dependencies(source).store
      :ok = :loom_store_mnesia.init()

      for table <- [
            :projects,
            :tasks,
            :executions,
            :events,
            :notifications,
            :activity,
            :cost_ledger
          ],
          record <- :loom_store.list(store, table) do
        :ok = :loom_store_mnesia.put(table, record)
      end

      stop_supervised!({Loom.Instance, "sdk-import"})
      assert {:ok, preview} = Loom.Import.preview("sdk-import", scope)
      assert {:ok, receipt} = Loom.Import.apply("sdk-import", scope, preview.digest)
      assert File.regular?(receipt.backup_path)
      target = start_supervised!({Loom, %{options | storage: :mnesia}})
      assert {:ok, ^completed} = Loom.get(target, context, id)
      assert {:ok, ^accepted} = Loom.decide_gate(target, context, decision)
      assert {:ok, %{workflow_id: ^id}} = Loom.submit(target, context, command)
      assert {:ok, ^receipt} = Loom.Import.apply("sdk-import", scope, preview.digest)

      assert {:error, %{code: :idempotency_conflict}} =
               Loom.decide_gate(target, context, %{decision | decision: :reject})

      revoked = %{context | actor: %{id: "host", authority_ref: "revoked"}}
      assert {:error, %{code: :forbidden}} = Loom.decide_gate(target, revoked, decision)
      refute_receive {:operation, _}
      stop_supervised!({Loom.Instance, "sdk-import"})
    after
      # Stop any surviving fixture instance before restoring shared test configuration.
      stop_supervised({Loom.Instance, "sdk-import"})
      Application.stop(:mnesia)

      if previous,
        do: Application.put_env(:mnesia, :dir, previous),
        else: Application.delete_env(:mnesia, :dir)

      File.rm_rf!(dir)
    end
  end
end
