# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.Router do
  @moduledoc "Mount the dashboard inside a host's authenticated browser pipeline."
  defmacro loom_dashboard(path, options) do
    quote bind_quoted: [path: path, options: options] do
      resolver = Keyword.fetch!(options, :resolver)
      session_name = Keyword.get(options, :as, :loom_dashboard)
      prefix = Phoenix.Router.scoped_path(__MODULE__, path)
      # Function components of the host: {module, function}.
      components = Map.new(Keyword.take(options, [:runs_actions, :workflow_actions, :account]))
      # A codec endpoint the browser asks to decode encrypted payloads.
      codec = Loom.Dashboard.Access.codec!(Keyword.get(options, :codec))

      hooks =
        Keyword.get(options, :on_mount, []) ++
          [{Loom.Dashboard.Access, {resolver, prefix, components, codec}}]

      scope path, alias: false, as: false do
        import Phoenix.LiveView.Router

        get("/guide", Loom.Dashboard.Guide, :index, private: %{loom_guide_base: prefix})
        get("/guide/:asset", Loom.Dashboard.Guide, :asset)

        live_session session_name, on_mount: hooks do
          live("/", Loom.Dashboard.Live, :index, as: session_name)
          live("/events", Loom.Dashboard.Live, :events, as: session_name)
          live("/scheduled", Loom.Dashboard.Live, :scheduled, as: session_name)
          live("/overview", Loom.Dashboard.Live, :overview, as: session_name)
          live("/storage", Loom.Dashboard.Live, :storage, as: session_name)
          live("/settings", Loom.Dashboard.Live, :settings, as: session_name)
          live("/organization", Loom.Dashboard.Live, :organization, as: session_name)
          live("/webhooks", Loom.Dashboard.Live, :webhooks, as: session_name)
          live("/workflows", Loom.Dashboard.Live, :workflows, as: session_name)
          live("/execution", Loom.Dashboard.Live, :execution, as: session_name)
          live("/sessions", Loom.Dashboard.Live, :sessions, as: session_name)
          live("/attention", Loom.Dashboard.Live, :attention, as: session_name)
          live("/schedules", Loom.Dashboard.Live, :schedules, as: session_name)
          live("/runs/:id", Loom.Dashboard.Live, :show, as: session_name)
        end
      end
    end
  end
end
