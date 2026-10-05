defmodule Loom.Dashboard.LifecycleTest do
  use ExUnit.Case, async: true
  alias Loom.Dashboard.Lifecycle

  defmodule Remote do
    def lifecycle_read(%{allowed: false}, _, _), do: {:error, %{code: :forbidden}}

    def lifecycle_read(_, :status, _),
      do: {:ok, %{account_usage: %{}, storage: %{}, usage: %{}, policy: %{}, imports: []}}

    def lifecycle_read(_, :archive_list, _),
      do: {:ok, %{entries: [%{workflow_id: "private-run", state: :pruned, bytes: 100}]}}

    def lifecycle_read(_, :restore_status, _), do: {:error, %{code: :forbidden}}
  end

  test "remote lifecycle adapter rechecks access and clears previously loaded rows on revocation" do
    socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, resolver: Remote}}
    loaded = Lifecycle.load(socket, %{allowed: true})
    assert [%{workflow_id: "private-run"}] = loaded.assigns.lifecycle.archives.entries
    assert loaded.assigns.lifecycle.recovery == %{state: :unavailable}
    revoked = Lifecycle.load(loaded, %{allowed: false})
    assert revoked.assigns.lifecycle == nil
    assert revoked.assigns.error == %{code: :forbidden}
  end
end
