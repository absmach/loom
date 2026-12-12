# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.LifecycleTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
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
    assert revoked.assigns.error == :forbidden
  end

  test "missing usage stays unknown while empty archive and import lists explain their state" do
    html = render_component(&Lifecycle.page/1, data: %{status: %{}, archives: %{}, recovery: %{}})
    assert html =~ "No archive records"
    assert html =~ "No import batches"
    assert html =~ "<dt>Unresolved usage</dt><dd>—</dd>"
    refute html =~ "<dt>Unresolved usage</dt><dd>No</dd>"
  end

  test "a database connection without TLS is called out; a verified one is not" do
    page = fn tls ->
      render_component(&Lifecycle.page/1,
        data: %{status: %{storage: %{database_tls: tls}}, archives: %{}, recovery: %{}}
      )
    end

    assert page.(:off) =~ ~s(id="database-tls-off")
    assert page.("off") =~ "not encrypted"
    refute page.(:verify) =~ "database-tls-off"
    refute page.(nil) =~ "database-tls-off"
  end

  test "wire records retain archive and import evidence and distinguish zero from unlimited" do
    html =
      render_component(&Lifecycle.page/1,
        data: %{
          status: %{
            "account_usage" => %{"hot_workflows" => 0},
            "policy" => %{"max_hot_workflows" => "infinity"},
            "usage" => %{"unknown" => false},
            "imports" => [
              %{
                "batch_id" => "batch-1",
                "state" => "staged",
                "received_rows" => 3,
                "expected_rows" => 8
              }
            ]
          },
          archives: %{
            "entries" => [
              %{"workflow_id" => "<private-run>", "state" => "archived", "bytes" => 512}
            ]
          },
          recovery: %{"state" => "unconfigured"}
        }
      )

    assert html =~ "<strong>0</strong>"
    assert html =~ "limit Unlimited"
    assert html =~ "<dt>Unresolved usage</dt><dd>No</dd>"
    assert html =~ "&lt;private-run&gt;"
    assert html =~ "batch-1"
    assert html =~ "3 / 8"
    refute html =~ "No archive records"
    refute html =~ "No import batches"
  end
end
