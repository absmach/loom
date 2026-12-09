# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Settings do
  @moduledoc false
  use Phoenix.Component
  alias Loom.Dashboard.{Administration, Live, Resources}

  @sections [
    {"general", "General"},
    {"appearance", "Appearance"},
    {"access", "Members & access"},
    {"integrations", "Integrations"},
    {"execution", "Execution & limits"},
    {"data", "Data & retention"},
    {"history", "Change history"}
  ]

  def selected(params) do
    value = params["settings_tab"]
    if Enum.any?(@sections, &(elem(&1, 0) == value)), do: value, else: "general"
  end

  def path(base, params, tab),
    do:
      Live.path(
        String.trim_trailing(base, "/") <> "/settings",
        Map.put(Map.take(params, ~w(workspace)), "settings_tab", tab)
      )

  attr(:base, :string, required: true)
  attr(:params, :map, required: true)
  attr(:tab, :string, required: true)

  def navigation(assigns) do
    assigns = assign(assigns, :sections, @sections)

    ~H"""
    <nav class="loom-settings-nav" aria-label="Settings sections">
      <.link
        :for={{id, label} <- @sections}
        id={"settings-section-#{id}"}
        patch={path(@base, @params, id)}
        aria-current={if @tab == id, do: "page"}
      >
        {label}
      </.link>
    </nav>
    """
  end

  attr(:base, :string, required: true)
  attr(:params, :map, required: true)
  attr(:tab, :string, required: true)
  attr(:state, :map, required: true)
  attr(:access, :map, required: true)

  def panels(assigns) do
    ~H"""
    <section :if={@tab == "appearance"} id="settings-appearance" class="loom-panel loom-admin-card">
      <h2>Appearance</h2>
      <p class="loom-settings-description">
        This browser · Changes apply immediately and are saved here when browser storage is available.
      </p>
      <div class="loom-settings-fields">
        <label for="settings-theme">
          Theme
          <select id="settings-theme" data-shell-preference="theme">
            <option value="dark">Dark</option><option value="light">Light</option>
          </select>
        </label>
        <label for="settings-sidebar">
          Desktop navigation
          <select id="settings-sidebar" data-shell-preference="sidebar">
            <option value="expanded">Icons and labels</option><option value="collapsed">
              Icons only
            </option>
          </select>
        </label>
      </div>
      <p class="loom-settings-description">
        Drag the sidebar edge to adjust its width. Double-click the edge to restore the default width. On small screens, navigation opens as a drawer.
      </p>
      <p class="loom-settings-description">
        Timestamps are displayed in UTC throughout the dashboard.
      </p>
      <p id="settings-preference-status" role="status" class="loom-muted"></p>
      <h3>Encrypted payloads</h3>
      <p class="loom-settings-description">
        This browser · Values your workers encrypt are shown decrypted when a codec endpoint is set. The browser sends them to that endpoint, which holds your keys; Loom never sees keys or plaintext. Leave it empty to use the host's endpoint, if any.
      </p>
      <div class="loom-settings-fields">
        <label for="settings-codec-endpoint">
          Codec endpoint
          <input
            id="settings-codec-endpoint"
            type="url"
            placeholder="https://codec.example.com"
            data-codec-setting
            autocomplete="off"
          />
        </label>
      </div>
      <p id="settings-codec-status" role="status" class="loom-muted"></p>
    </section>
    <section :if={@tab == "access"} id="settings-access" class="loom-panel loom-admin-card">
      <h2>Members &amp; access</h2>
      <p class="loom-settings-description">Workspace · {@access.title}</p>
      <dl class="loom-admin-facts">
        <div>
          <dt>Signed-in actor</dt><dd>{@access.context.actor.id}</dd>
        </div>
      </dl>
      <p class="loom-settings-description">
        Manage viewer, operator and owner access in Organization. Changes require review and a reason.
      </p>
      <.link navigate={Administration.path(@base, :organization, @params)} class="loom-button">Manage members →</.link>
      <p class="loom-settings-description">
        Your host application manages sign-in and authenticated identities.
      </p>
    </section>
    <section
      :if={@tab == "integrations"}
      id="settings-integrations"
      class="loom-panel loom-admin-card"
    >
      <h2>Integrations</h2>
      <p class="loom-settings-description">Workspace · {@access.title}</p>
      <h3>Incoming webhooks</h3>
      <p class="loom-settings-description">
        Connect product events to registered workflows. Manage endpoints, signing credentials, enabled status and recent deliveries.
      </p>
      <.link navigate={Administration.path(@base, :webhooks, @params)} class="loom-button">Manage webhooks →</.link>
      <p class="loom-settings-description">
        Available integrations and editing permissions are supplied by your host application.
      </p>
    </section>
    <section :if={@tab == "execution"} id="settings-execution" class="loom-panel loom-admin-card">
      <h2>Execution &amp; limits</h2>
      <p class="loom-settings-description">
        Entire Loom instance · These controls can affect multiple workspaces.
      </p>
      <div class="loom-settings-destinations">
        <div>
          <h3>Admission limits</h3>
          <p class="loom-settings-description">
            Review local worker capacity and the limit on outstanding operations. Changes apply to new admissions.
          </p>
          <.link
            navigate={
              Resources.execution_path(
                @base,
                Map.put(Map.take(@params, ~w(workspace)), "resource_tab", "capacity")
              )
            }
            class="loom-button"
          >Manage capacity →</.link>
        </div>
        <div>
          <h3>Usage &amp; budget</h3>
          <p class="loom-settings-description">
            Inspect verified usage and the budget controls enabled for this instance.
          </p>
          <.link
            navigate={Live.path(@base, Map.put(Map.take(@params, ~w(workspace)), "view", "usage"))}
            class="loom-button"
          >Open usage &amp; budget →</.link>
        </div>
      </div>
    </section>
    <section :if={@tab == "data"} id="settings-data" class="loom-panel loom-admin-card">
      <h2>Data &amp; retention</h2>
      <p class="loom-settings-description">
        Host-managed · Your application configures retention and redaction. Reported settings appear below.
      </p>
      <.link
        navigate={
          Live.path(String.trim_trailing(@base, "/") <> "/storage", Map.take(@params, ~w(workspace)))
        }
        class="loom-button"
      >Inspect storage →</.link>
    </section>
    <section :if={@tab == "history"} id="settings-history" class="loom-panel loom-admin-card">
      <h2>Change history</h2>
      <p class="loom-settings-description">
        Workspace · Recent administration changes shared by your host, including who made each change and why.
      </p>
      <p :if={@state.data && (@state.data[:audit] || []) == []} class="loom-muted">
        {if @state.data[:audit_available] == false or not Map.has_key?(@state.data, :audit),
          do: "Change history is not shared with your current access.",
          else: "No recent changes recorded."}
      </p>
    </section>
    """
  end
end
