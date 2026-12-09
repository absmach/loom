# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Administration do
  @moduledoc false
  use Phoenix.Component
  import Loom.Dashboard.Components
  alias Loom.Dashboard.Live

  def preview(socket, fields) do
    section = socket.assigns.live_action
    state = socket.assigns.administration

    if (section in [:settings, :organization, :webhooks] and state) && state.data &&
         state.data[:editable] do
      fields = Map.take(fields, ~w(action id label actor role event template enabled reason))

      if Enum.all?(fields, fn {_, v} -> is_binary(v) and byte_size(v) <= 2048 end) and
           String.trim(fields["reason"] || "") != "" do
        template = Enum.find(state.data[:templates] || [], &(&1.id == fields["template"]))

        fields =
          if section == :webhooks and fields["action"] == "webhooks",
            do: Map.put(fields, "template_digest", (template && template[:digest]) || ""),
            else: fields

        pending = %{
          section: section,
          fields: fields,
          expected_revision: state.data.revision,
          command_id:
            "admin-" <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false),
          identity: Loom.Dashboard.Actions.identity(socket.assigns.access)
        }

        assign(socket, admin_pending: pending, admin_notice: nil)
      else
        assign(socket, admin_notice: "Enter a reason and valid field values.")
      end
    else
      assign(socket, admin_pending: nil, admin_notice: "Changes are not authorized.")
    end
  end

  def confirm(%{assigns: %{admin_pending: nil}} = socket), do: socket

  def confirm(socket) do
    p = socket.assigns.admin_pending

    result =
      with {:ok, access} <- Loom.Dashboard.Access.resolve(socket),
           true <-
             p.section == socket.assigns.live_action and
               p.identity == Loom.Dashboard.Actions.identity(access),
           true <- function_exported?(socket.assigns.resolver, :administration_command, 3) do
        socket.assigns.resolver.administration_command(
          access,
          p.section,
          Map.drop(p, [:section, :identity])
        )
      else
        _ -> {:error, :forbidden}
      end

    case result do
      {:ok, _} ->
        assign(socket,
          admin_pending: nil,
          admin_notice: "Change saved · #{p.command_id}",
          administration: read(socket.assigns.resolver, socket.assigns.access, p.section)
        )

      {:error, :unavailable} ->
        assign(socket,
          admin_notice: "Outcome unavailable. Confirm again to retry the identical change."
        )

      {:error, reason} ->
        assign(socket,
          admin_pending: nil,
          admin_notice: failure(reason),
          administration: read(socket.assigns.resolver, socket.assigns.access, p.section)
        )
    end
  rescue
    _ ->
      assign(socket,
        admin_notice: "Outcome unavailable. Confirm again to retry the identical change."
      )
  end

  defp failure(:stale_revision),
    do: "Configuration changed. Review the current values and try again."

  defp failure(:forbidden), do: "Changes are no longer authorized."
  defp failure(:last_owner), do: "The workspace must retain an owner."
  defp failure(_), do: "Change rejected. Check the fields and current permissions."

  def path(base, section, params),
    do:
      Live.path(
        String.trim_trailing(base, "/") <> "/" <> to_string(section),
        Map.take(params, ~w(workspace))
      )

  def title(:settings), do: "Settings"
  def title(:organization), do: "Organization"
  def title(:webhooks), do: "Webhooks"

  def read(resolver, access, section) do
    if function_exported?(resolver, :administration, 2) do
      with {:ok, data} <- resolver.administration(access, section),
           true <- valid?(data) do
        %{data: data, error: nil}
      else
        _ -> %{data: nil, error: :unavailable}
      end
    else
      %{data: nil, error: :unconfigured}
    end
  rescue
    _ -> %{data: nil, error: :unavailable}
  catch
    _, _ -> %{data: nil, error: :unavailable}
  end

  defp valid?(%{entries: entries} = data) when is_list(entries) do
    length(entries) <= 100 and Enum.all?(entries, &entry?/1) and
      length(Enum.uniq_by(entries, & &1.id)) == length(entries) and
      data[:editable] in [nil, false, true] and
      (data[:editable] != true or (is_integer(data[:revision]) and data.revision >= 0)) and
      valid_templates?(data[:templates] || []) and
      path?(Map.get(data, :manage_path)) and byte_size(Jason.encode!(data)) <= 131_072
  end

  defp valid?(_), do: false

  defp valid_templates?(templates) when is_list(templates) do
    length(templates) <= 20 and
      Enum.all?(templates, fn
        %{id: id, label: label, digest: digest} ->
          text?(id, 256) and text?(label, 160) and text?(digest, 256)

        _ ->
          false
      end)
  end

  defp valid_templates?(_), do: false

  defp entry?(%{id: id, label: label, details: details} = entry) when is_list(details) do
    text?(id, 256) and text?(label, 160) and length(details) <= 16 and
      Enum.all?(details, fn
        %{label: k, value: v} -> text?(k, 160) and text?(v, 2048)
        _ -> false
      end) and (is_nil(entry[:status]) or text?(entry.status, 80)) and path?(entry[:path])
  end

  defp entry?(_), do: false

  defp text?(value, max),
    do: is_binary(value) and byte_size(value) in 1..max and String.valid?(value)

  defp path?(nil), do: true

  defp path?(value) when is_binary(value) do
    byte_size(value) in 1..2048 and String.valid?(value) and String.starts_with?(value, "/") and
      not String.starts_with?(value, "//") and not Regex.match?(~r/[\\\\\s\x00-\x1f\x7f]/u, value)
  end

  defp path?(_), do: false

  attr(:state, :map, required: true)
  attr(:section, :atom, required: true)
  attr(:access, :map, required: true)
  attr(:base, :string, required: true)
  attr(:params, :map, required: true)
  attr(:pending, :map, default: nil)
  attr(:notice, :string, default: nil)

  def page(assigns) do
    assigns = assign(assigns, :settings_tab, Loom.Dashboard.Settings.selected(assigns.params))

    ~H"""
    <div id={"#{@section}-page"}>
      <div class="loom-heading">
        <div>
          <h1>{title(@section)}</h1><p>{description(@section)}</p>
        </div>
        <.link
          :if={@state.data && @state.data[:manage_path]}
          href={@state.data.manage_path}
          class="loom-button"
        >Manage in host →</.link>
      </div>
      <div class={if @section == :settings, do: "loom-settings-layout", else: "loom-admin-stack"}>
        <Loom.Dashboard.Settings.navigation
          :if={@section == :settings}
          base={@base}
          params={@params}
          tab={@settings_tab}
        />
        <div class="loom-admin-content">
          <p :if={@notice} class="loom-callout" role="status">{@notice}</p>
          <section
            :if={@pending && @pending.section == @section}
            id="admin-confirmation"
            class="loom-panel loom-admin-card"
            aria-label="Review change"
          >
            <h2>Review change</h2><p>
              Workspace: {@access.title} · revision {@pending.expected_revision}
            </p>
            <dl class="loom-admin-facts">
              <div :for={{key, value} <- Enum.sort(@pending.fields)}>
                <dt>{key}</dt><dd>{value}</dd>
              </div>
            </dl>
            <p class="loom-muted">
              Only this reviewed change will be applied. Current permissions and revision are checked again.
            </p>
            <div class="loom-action-buttons">
              <button class="loom-button loom-button-primary" phx-click="admin_confirm">Confirm change</button><button
                class="loom-button"
                phx-click="admin_cancel"
              >Cancel</button>
            </div>
          </section>
          <details
            :if={
              @state.data && @state.data[:editable] && !@pending &&
                (@section != :settings || @settings_tab == "general")
            }
            id="admin-editor"
            phx-mounted={Phoenix.LiveView.JS.ignore_attributes("open")}
            open={@section == :settings || @state.data.entries == []}
            class="loom-panel loom-admin-card loom-admin-editor"
          >
            <summary>
              {if @section == :settings,
                do: "Workspace settings",
                else:
                  if(@section == :organization, do: "Add or update a member", else: "Create webhook")}
            </summary>
            <form id={"admin-form-#{@section}"} phx-submit="admin_preview" class="loom-admin-form">
              <input type="hidden" name="admin[action]" value={to_string(@section)} />
              <label :if={@section == :settings}>Display name<input
                name="admin[label]"
                value={@access.title}
                maxlength="160"
                required
              /></label>
              <label :if={@section == :organization}>Actor ID<input
                name="admin[actor]"
                placeholder="Existing authenticated identity"
                maxlength="160"
                required
              /></label>
              <label :if={@section == :organization}>Role<select name="admin[role]"><option value="viewer">
                Viewer
              </option><option value="operator">Operator</option><option value="owner">Owner</option><option value="removed">
                Remove access
              </option></select></label>
              <label :if={@section == :webhooks}>Name<input
                name="admin[label]"
                maxlength="160"
                required
              /></label>
              <label :if={@section == :webhooks}>Event type<input
                name="admin[event]"
                placeholder="requirements.confirmed"
                maxlength="160"
                required
              /></label>
              <label :if={@section == :webhooks}>Workflow template<select
                name="admin[template]"
                required
              ><option
                :for={t <- @state.data[:templates] || []}
                value={t.id}
              >
                {t.label}
              </option></select></label>
              <label>Reason<input name="admin[reason]" maxlength="512" required /></label>
              <button class="loom-button loom-button-primary">Review change</button>
            </form>
          </details>
          <section
            :if={@section == :settings && @settings_tab == "general"}
            id="settings-general"
            class="loom-panel loom-admin-card"
          >
            <h2>Workspace identity</h2>
            <p class="loom-settings-description">
              Workspace · The display name is editable with permission. These identifiers are assigned by your host application.
            </p>
            <dl class="loom-admin-facts">
              <div>
                <dt>Display name</dt><dd>{@access.title}</dd>
              </div>
              <div :for={key <- [:application, :tenant, :resource]}>
                <dt>{String.capitalize(to_string(key))} ID</dt><dd>{@access.context.scope[key]}</dd>
              </div>
              <div>
                <dt>Evidence timezone</dt><dd>UTC</dd>
              </div>
            </dl>
          </section>
          <Loom.Dashboard.Settings.panels
            :if={@section == :settings}
            base={@base}
            params={@params}
            tab={@settings_tab}
            state={@state}
            access={@access}
          />
          <section :if={@section == :organization} class="loom-panel loom-admin-card">
            <h2>Your access</h2>
            <dl class="loom-admin-facts">
              <div>
                <dt>Signed-in actor</dt><dd>{@access.context.actor.id}</dd>
              </div>
              <div>
                <dt>Workspace</dt><dd>{@access.title}</dd>
              </div>
            </dl>
            <p class="loom-muted">Membership and roles are managed by your host application.</p>
          </section>
          <section :if={@section == :organization && @state.data} class="loom-panel loom-member-panel">
            <div class="loom-panel-title">
              <h2>Workspace members</h2><span>{length(@state.data.entries)} members</span>
            </div>
            <div class="loom-table-scroll">
              <table class="loom-table" id="organization-members">
                <thead>
                  <tr>
                    <th>Member</th><th>Role</th><th>Workspace scope</th><th>Status</th>
                  </tr>
                </thead><tbody>
                  <tr :for={entry <- @state.data.entries} data-entry={entry.id}>
                    <td>
                      <span class="loom-member-name"><span class="loom-avatar">{entry.label
                      |> String.first()
                      |> String.upcase()}</span><strong>{entry.label}<small :if={
                        entry.id == @access.context.actor.id
                      }>You</small></strong></span>
                    </td>
                    <td>
                      <span class="loom-badge" data-role={entry[:status]}>{entry[:status] || "Unknown"}</span>
                    </td><td>
                      {@access.title}
                    </td><td><span class="loom-badge status-completed">Active</span></td>
                  </tr>
                </tbody>
              </table>
            </div>
          </section>
          <div class={@section == :webhooks && "loom-integration-layout"}>
            <div
              :if={
                @state.data &&
                  (@section == :webhooks || (@section == :settings && @settings_tab == "data"))
              }
              class="loom-admin-grid"
            >
              <section
                :for={entry <- @state.data.entries}
                class="loom-panel loom-admin-card"
                data-entry={entry.id}
              >
                <header>
                  <h2>{entry.label}</h2><span
                    :if={entry[:status]}
                    class={["loom-badge", entry.status == "Enabled" && "health-healthy"]}
                  >{entry.status}</span>
                </header>
                <dl class="loom-admin-facts">
                  <div :for={detail <- entry.details}>
                    <dt>{detail.label}</dt><dd>{detail.value}</dd>
                  </div>
                </dl>
                <.link :if={entry[:path]} href={entry.path} class="loom-text-link">Open in host →</.link>
                <form
                  :if={@section == :webhooks && @state.data[:editable]}
                  phx-submit="admin_preview"
                  class="loom-admin-form"
                  id={"webhook-toggle-#{entry.id}"}
                >
                  <input type="hidden" name="admin[action]" value="toggle_webhook" /><input
                    type="hidden"
                    name="admin[id]"
                    value={entry.id}
                  />
                  <input
                    type="hidden"
                    name="admin[enabled]"
                    value={if entry.status == "Enabled", do: "false", else: "true"}
                  />
                  <label>Reason<input name="admin[reason]" required maxlength="512" /></label>
                  <button class="loom-button">{if entry.status == "Enabled",
                    do: "Disable webhook",
                    else: "Enable webhook"}</button>
                </form>
              </section>
              <div :if={@state.data.entries == []} class="loom-panel loom-empty">
                <h2>{empty_title(@section)}</h2><p>No records are visible in this workspace.</p>
              </div>
            </div>
            <section
              :if={@section == :webhooks}
              class="loom-panel loom-admin-card loom-delivery-contract"
            >
              <h2>Delivery contract</h2>
              <p class="loom-muted">
                Your host verifies incoming signatures, maps events to authorized workflows and retains delivery receipts. Open Events to inspect the resulting workflow history.
              </p>
              <.link
                navigate={Loom.Dashboard.Discovery.path(@base, :events, @params)}
                class="loom-text-link"
              >Inspect events →</.link>
            </section>
          </div>
          <details
            :if={
              @state.data && (@state.data[:audit] || []) != [] &&
                (@section != :settings || @settings_tab == "history")
            }
            id={"#{@section}-recent-changes"}
            phx-mounted={Phoenix.LiveView.JS.ignore_attributes("open")}
            open={@section == :settings}
            class="loom-panel loom-admin-card"
          >
            <summary>Recent changes</summary><ol class="loom-admin-audit">
              <li :for={entry <- @state.data.audit}>
                <strong>{entry.action}</strong>
                · {entry.actor} · {entry.reason}<small>{entry.command_id} · {timestamp(entry.at)} UTC</small>
              </li>
            </ol>
          </details>
          <section
            :if={@section == :webhooks && @state.data}
            class="loom-panel"
          >
            <div class="loom-panel-title">
              <h2>Recent deliveries</h2><span>Latest 20</span>
            </div>
            <div class="loom-table-scroll">
              <table class="loom-table">
                <thead>
                  <tr>
                    <th>Event ID</th><th>Webhook</th><th>Status</th><th>Run</th>
                  </tr>
                </thead><tbody>
                  <tr :if={(@state.data[:deliveries] || []) == []}>
                    <td colspan="4" class="loom-muted">
                      No deliveries recorded. Incoming events appear here with their resulting run.
                    </td>
                  </tr>
                  <tr :for={d <- @state.data[:deliveries] || []}>
                    <td>{d.event_id}</td><td>{d.webhook_id}</td><td>{d.status}</td><td>
                      <.link
                        :if={d.workflow_id}
                        navigate={
                          Live.run_path(@base, d.workflow_id, Map.take(@params, ~w(workspace)))
                        }
                      >Inspect run →</.link>
                    </td>
                  </tr>
                </tbody>
              </table>
            </div>
          </section>
          <div :if={@state.error} class="loom-panel loom-empty" role="status">
            <.icon name={if @section == :webhooks, do: "webhook", else: "settings"} />
            <h2>
              {if @state.error == :unconfigured,
                do: empty_title(@section),
                else: "Host information unavailable"}
            </h2>
            <p>
              {if @state.error == :unconfigured,
                do: unconfigured(@section),
                else: "Access or configuration may have changed. Refresh to check again."}
            </p>
            <.link
              :if={@state.error != :unconfigured}
              navigate={path(@base, @section, @params)}
              class="loom-button"
            >Refresh</.link>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp description(:settings), do: "Manage your workspace, preferences and operational settings."
  defp description(:organization), do: "The people behind the decisions."
  defp description(:webhooks), do: "Bring product events into the workflow."
  defp empty_title(:settings), do: "No additional settings supplied"
  defp empty_title(:organization), do: "Member directory not supplied"
  defp empty_title(:webhooks), do: "No webhook integrations supplied"

  defp unconfigured(:settings),
    do: "Your host application owns instance configuration and evidence retention."

  defp unconfigured(:organization),
    do: "Your host application owns invitations, membership and access policies."

  defp unconfigured(:webhooks),
    do: "Connect your host's webhook catalog to view integrations and open their settings here."
end
