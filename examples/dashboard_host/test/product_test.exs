# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.ProductTest do
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import Plug.Conn
  @endpoint DashboardHost.Endpoint
  alias DashboardHost.Administration, as: Admin

  defp access(workspace \\ "sandbox") do
    {:ok, access} = DashboardHost.Access.resolve_target(%{"demo_user" => "operator"}, workspace)
    access
  end

  defp unique, do: "product-#{System.unique_integer([:positive, :monotonic])}"

  defp command(access, section, fields) do
    fields =
      if fields["action"] == "webhooks" do
        {:ok, templates} = DashboardHost.Access.schedule_templates(access)
        template = Enum.find(templates, &(&1.id == fields["template"]))
        Map.put(fields, "template_digest", Admin.template_digest(template))
      else
        fields
      end

    {:ok, revision, _} = Admin.snapshot(access.workspace)

    command = %{
      command_id: unique(),
      expected_revision: revision,
      fields: Map.put(fields, "reason", "Product verification")
    }

    {Admin.command(access, section, command), command}
  end

  test "settings use durable revision checks, scoped receipts and live labels" do
    a = access()
    {:ok, _, original} = Admin.snapshot(a.workspace)

    on_exit(fn ->
      command(a, :settings, %{"action" => "settings", "label" => original["label"]})
    end)

    {{:ok, receipt}, exact} =
      command(a, :settings, %{"action" => "settings", "label" => "Product sandbox"})

    assert {:ok, ^receipt} = Admin.command(a, :settings, exact)

    assert {:error, :idempotency_conflict} =
             Admin.command(a, :settings, put_in(exact.fields["label"], "Changed"))

    assert {:error, :stale_revision} =
             Admin.command(a, :settings, %{exact | command_id: unique()})

    assert {:ok, %{title: "Product sandbox"}} =
             DashboardHost.Access.resolve_target(%{"demo_user" => "operator"}, "sandbox")

    {:ok, view, _} = live(build_conn(), "/loom/settings?workspace=sandbox")
    assert has_element?(view, "#settings-nav[aria-current=page]")
    refute has_element?(view, "nav[aria-label=Administration]")
    assert has_element?(view, "nav[aria-label='Settings sections']")
    assert has_element?(view, "#settings-section-general[aria-current=page]")
    assert has_element?(view, "#settings-page dt", "Application ID")
    assert has_element?(view, "#settings-page dt", "Tenant ID")
    assert has_element?(view, "#settings-page dt", "Resource ID")

    view
    |> form("#admin-form-settings",
      admin: %{action: "settings", label: "Reviewed sandbox", reason: "Rename workspace"}
    )
    |> render_submit()

    assert has_element?(view, "#admin-confirmation", "Reviewed sandbox")
    view |> element("#settings-section-appearance") |> render_click()
    assert has_element?(view, "#settings-appearance")
    assert has_element?(view, "#admin-confirmation", "Reviewed sandbox")
    assert {:ok, _, %{"label" => "Product sandbox"}} = Admin.snapshot("sandbox")
    view |> element("#settings-section-general") |> render_click()
    view |> element("#admin-confirmation button", "Confirm change") |> render_click()
    assert has_element?(view, "[role=status]", "Change saved")
    assert {:ok, _, %{"label" => "Reviewed sandbox"}} = Admin.snapshot("sandbox")
    assert {:ok, _, %{"label" => "Studio"}} = Admin.snapshot("studio")
    view |> element("#settings-section-history") |> render_click()
    assert has_element?(view, "#settings-recent-changes", "Rename workspace")
    view |> element("#settings-section-data") |> render_click()
    assert has_element?(view, "[data-entry=evidence]", "Event retention")
    refute has_element?(view, "#admin-form-settings")
    render_patch(view, "/loom/settings?workspace=sandbox&settings_tab=invalid")
    assert has_element?(view, "#settings-section-general[aria-current=page]")
  end

  test "membership controls actual access and revocation clears an open page" do
    a = access()
    actor = unique()

    {{:ok, _}, _} =
      command(a, :organization, %{
        "action" => "organization",
        "actor" => actor,
        "role" => "viewer"
      })

    assert {:ok, viewer} = DashboardHost.Access.resolve_target(%{"demo_user" => actor}, "sandbox")

    assert {:error, :forbidden} =
             DashboardHost.Access.resolve_target(%{"demo_user" => actor}, "studio")

    assert {:ok, %{editable: false}} = Admin.catalog(viewer, :organization)
    assert {:ok, %{audit_available: false, audit: []}} = Admin.catalog(viewer, :settings)
    assert :deny == DashboardHost.Policy.authorize(:submit, viewer.context, %{}, %{})
    assert :allow == DashboardHost.Policy.authorize(:read, viewer.context, %{}, %{})
    conn = build_conn() |> init_test_session(%{"demo_user" => actor})
    {:ok, settings, _} = live(conn, "/loom/settings?workspace=sandbox&settings_tab=history")
    assert has_element?(settings, "#settings-history", "not shared with your current access")
    refute has_element?(settings, "#settings-recent-changes")
    settings |> element("#settings-section-general") |> render_click()
    refute has_element?(settings, "#admin-form-settings")
    {:ok, view, _} = live(conn, "/loom/organization?workspace=sandbox")
    refute has_element?(view, "#admin-form-organization")

    {{:ok, _}, _} =
      command(a, :organization, %{
        "action" => "organization",
        "actor" => actor,
        "role" => "removed"
      })

    send(view.pid, :refresh)
    assert has_element?(view, ".loom-error")
    refute has_element?(view, "#organization-page")

    {{:error, :last_owner}, _} =
      command(a, :organization, %{
        "action" => "organization",
        "actor" => "demo-operator",
        "role" => "viewer"
      })
  end

  test "signed webhooks submit once, retain deliveries, reject tampering and disable delivery" do
    a = access()
    label = unique()

    {{:ok, _}, _} =
      command(a, :webhooks, %{
        "action" => "webhooks",
        "label" => label,
        "event" => "requirements.confirmed",
        "template" => "demo-draft"
      })

    {:ok, _, data} = Admin.snapshot(a.workspace)
    {id, _} = Enum.find(data["webhooks"], fn {_, h} -> h["label"] == label end)
    body = Jason.encode!(%{id: unique(), type: "requirements.confirmed", input: %{}})
    assert signed(id, body).status == 403

    {{:ok, _}, _} =
      command(a, :webhooks, %{"action" => "toggle_webhook", "id" => id, "enabled" => "true"})

    response = signed(id, body)
    assert response.status == 202
    result = json_response(response, 202)
    assert result["duplicate"] == false
    duplicate = signed(id, body) |> json_response(202)
    assert duplicate["duplicate"] == true
    assert duplicate["workflow_id"] == result["workflow_id"]
    assert {:ok, _} = Loom.get(a.instance, a.context, result["workflow_id"])
    changed = body |> Jason.decode!() |> Map.put("input", %{"new" => true}) |> Jason.encode!()
    assert signed(id, changed).status == 409
    assert signed(id, body, "wrong-key").status == 403
    assert signed(id, body, nil, System.system_time(:second) - 301).status == 403
    assert [%{status: "accepted", workflow_id: run} | _] = Admin.deliveries(a)
    assert run == result["workflow_id"]
    {:ok, view, _} = live(build_conn(), "/loom/webhooks?workspace=sandbox")
    assert has_element?(view, "[data-entry='#{id}']", "Enabled")
    assert has_element?(view, "a[href*='#{run}']")
    refute render(view) =~ Admin.signing_key(id)
    credentials = get(build_conn(), "/demo/webhooks/#{id}/credentials?workspace=sandbox")
    assert json_response(credentials, 200)["signing_key"] == Admin.signing_key(id)
    assert get_resp_header(credentials, "cache-control") == ["no-store"]

    {{:ok, _}, _} =
      command(a, :webhooks, %{"action" => "toggle_webhook", "id" => id, "enabled" => "false"})

    assert signed(id, body).status == 403
  end

  test "discovery reads real events, enforces scope, filters and expires cursors" do
    a = access("studio")
    name = unique()
    c = Loom.Workflow.submission(Loom.Testing.fixture(), name, name, %{"mode" => "wait"})
    {:ok, %{workflow_id: run}} = Loom.submit(a.instance, a.context, c)
    {:ok, _} = Loom.Testing.await_status(a.instance, a.context, run, :waiting_for_approval)
    assert {:ok, %{entries: [_ | _]}} = Loom.event_feed(a.instance, a.context)
    {:ok, unfiltered, _} = live(build_conn(), "/loom/events?workspace=studio")
    assert has_element?(unfiltered, "#discovery-table")
    refute render(unfiltered) =~ "Data unavailable"
    {:ok, page} = Loom.event_feed(a.instance, a.context, limit: 1, search: run)
    assert page.total > 1
    assert hd(page.entries).workflow_id == run

    assert {:ok, next} =
             Loom.event_feed(a.instance, a.context,
               limit: 1,
               search: run,
               cursor: page.next_cursor
             )

    refute hd(next.entries).sequence == hd(page.entries).sequence

    assert {:error, %{code: :stale_cursor}} =
             Loom.event_feed(a.instance, a.context, cursor: page.next_cursor, search: "different")

    other = put_in(a.context, [:scope, :resource], "unrelated")
    assert {:ok, %{total: 0}} = Loom.event_feed(a.instance, other, search: run)

    assert {:error, %{code: :query_limit_exceeded}} =
             Loom.event_feed(a.instance, a.context, event_scan_limit: 1)

    {:ok, view, _} = live(build_conn(), "/loom/events?workspace=studio&discovery_q=#{run}")
    assert has_element?(view, "#events-nav[aria-current=page]")
    assert has_element?(view, "#discovery-table [data-workflow='#{run}']")
    view |> form("#discovery-filters", filters: %{q: "no-such-run", type: ""}) |> render_change()
    assert_patch(view)
    assert has_element?(view, ".loom-empty", "No matching records")
    {:ok, scheduled, _} = live(build_conn(), "/loom/scheduled?workspace=studio")
    assert has_element?(scheduled, "#scheduled-page")
  end

  defp signed(id, body, key \\ nil, seconds \\ System.system_time(:second)) do
    time = to_string(seconds)

    signature =
      :crypto.mac(:hmac, :sha256, key || Admin.signing_key(id), time <> "." <> body)
      |> Base.encode16(case: :lower)

    build_conn()
    |> put_req_header("content-type", "application/json")
    |> put_req_header("x-loom-timestamp", time)
    |> put_req_header("x-loom-signature", signature)
    |> post("/hooks/#{id}", body)
  end
end
