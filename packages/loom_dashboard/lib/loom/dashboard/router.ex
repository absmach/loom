defmodule Loom.Dashboard.Router do
  @moduledoc "Mount the dashboard inside a host's authenticated browser pipeline."
  defmacro loom_dashboard(path, options) do
    quote bind_quoted: [path: path, options: options] do
      resolver = Keyword.fetch!(options, :resolver)
      session_name = Keyword.get(options, :as, :loom_dashboard)
      prefix = Phoenix.Router.scoped_path(__MODULE__, path)
      hooks = Keyword.get(options, :on_mount, []) ++ [{Loom.Dashboard.Access, {resolver, prefix}}]

      scope path, alias: false, as: false do
        import Phoenix.LiveView.Router

        live_session session_name, on_mount: hooks do
          live("/", Loom.Dashboard.Live, :index, as: session_name)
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
