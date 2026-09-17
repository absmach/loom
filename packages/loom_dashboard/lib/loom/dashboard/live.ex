defmodule Loom.Dashboard.Live do
  use Phoenix.LiveView, layout: false
  import Loom.Dashboard.Components
  alias Loom.Dashboard.{Access, Actions, Graph}

  @statuses ~w(running waiting_for_approval cancelling completed failed rejected cancelled suspended)

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Process.send_after(self(), :refresh, 1000)

    {:ok,
     assign(socket,
       page_title: "Loom · Runs",
       access: nil,
       error: nil,
       actions: [],
       pending_action: nil,
       action_notice: nil,
       runs: [],
       run: nil,
       events: [],
       subscription: nil,
       params: %{},
       selected: nil,
       evidence: nil,
       evidence_error: nil,
       graph: nil,
       next_cursor: "",
       has_more: false,
       event_cursor: 0,
       event_more: false
     )}
  end

  @impl true
  def handle_params(params, _, socket) do
    socket = stop_subscription(socket)

    params = %{
      "q" => text(params["q"], 64),
      "status" => valid_status(params["status"]),
      "after" => text(params["after"], 256),
      "event_after" => cursor(params["event_after"]),
      "step" => text(params["step"], 256),
      "attempt" => text(params["attempt"], 256),
      "log_q" => text(params["log_q"], 128),
      "id" => params["id"]
    }

    {:noreply,
     socket
     |> assign(params: params, pending_action: nil, action_notice: nil)
     |> refresh()
     |> subscribe()}
  end

  @impl true
  def handle_event("filter", %{"filters" => filters}, socket) when is_map(filters) do
    params = %{"q" => text(filters["q"], 64), "status" => valid_status(filters["status"])}
    {:noreply, push_patch(socket, to: path(socket.assigns.base_path, params))}
  end

  def handle_event("filter_logs", %{"logs" => filters}, socket)
      when is_map(filters) and not is_nil(socket.assigns.run) do
    params =
      socket.assigns.params
      |> Map.take(["step", "attempt", "event_after"])
      |> Map.put("log_q", text(filters["q"], 128))

    {:noreply,
     push_patch(socket,
       to: run_path(socket.assigns.base_path, socket.assigns.run.workflow_id, params)
     )}
  end

  def handle_event(
        "begin_action",
        %{"action" => name, "revision" => revision, "step" => step},
        socket
      ) do
    action = Enum.find([:approve, :reject, :cancel], &(to_string(&1) == name))
    run = socket.assigns.run
    selected = socket.assigns.selected

    with true <- not is_nil(run) and not is_nil(selected),
         :ok <-
           check(revision == to_string(run.revision) and step == selected.id, :stale_revision),
         {:ok, access} <- Access.resolve(socket),
         true <- Actions.identity(access) == Actions.identity(socket.assigns.access),
         true <- action in Actions.available(socket.assigns.resolver, access, run, selected),
         {:ok, pending} <- Actions.begin(action, run, selected, access) do
      {:noreply, assign(socket, pending_action: pending, action_notice: nil)}
    else
      {:error, error} ->
        {:noreply, action_error(socket, error)}

      _ ->
        {:noreply,
         socket
         |> assign(pending_action: nil, action_notice: Actions.error(:forbidden))
         |> refresh()}
    end
  end

  def handle_event("dismiss_action", _, socket),
    do: {:noreply, assign(socket, pending_action: nil, action_notice: nil)}

  def handle_event("confirm_action", params, %{assigns: %{pending_action: pending}} = socket)
      when not is_nil(pending) do
    with {:ok, access} <- Access.resolve(socket),
         :ok <- check(Actions.identity(access) == pending.binding, :forbidden),
         {:ok, run} <- Loom.get(access.instance, access.context, pending.command.workflow_id),
         :ok <-
           check(
             not is_nil(pending.prepared) or run.revision == pending.command.expected_revision,
             :stale_revision
           ),
         selected <- Enum.find(run.steps, &(&1.id == pending.step_id)),
         allowed <-
           if(pending.prepared,
             do: Actions.permissions(socket.assigns.resolver, access, run),
             else: Actions.available(socket.assigns.resolver, access, run, selected)
           ),
         :ok <- check(pending.action in allowed, :forbidden),
         {:ok, command} <-
           Actions.prepare(
             socket.assigns.resolver,
             access,
             pending,
             case params do
               %{"action" => %{"reason" => reason}} -> reason
               _ -> nil
             end
           ) do
      pending = %{pending | prepared: command}
      socket = assign(socket, pending_action: pending)

      case Actions.dispatch(access, pending.action, command) do
        {:ok, _} ->
          notice =
            case pending.action do
              :approve ->
                "Approval accepted."

              :reject ->
                "Rejection accepted."

              :cancel ->
                "Cancellation requested. Active effects may still require reconciliation."
            end

          {:noreply, socket |> assign(pending_action: nil, action_notice: notice) |> refresh()}

        {:error, error} ->
          {:noreply, action_error(socket, error)}
      end
    else
      {:error, error} -> {:noreply, action_error(socket, error)}
    end
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  defp check(true, _), do: :ok
  defp check(_, code), do: {:error, %{code: code}}

  defp action_error(socket, error) do
    code = if is_map(error), do: Map.get(error, :code), else: :forbidden

    pending =
      if code in [:unavailable, :invalid_reason], do: socket.assigns.pending_action, else: nil

    socket |> assign(pending_action: pending, action_notice: Actions.error(code)) |> refresh()
  end

  @impl true
  def handle_info(:refresh, socket) do
    Process.send_after(self(), :refresh, 1000)
    {:noreply, refresh(socket)}
  end

  def handle_info({:loom_events, pid, _events, cursor}, %{assigns: %{subscription: pid}} = socket) do
    socket = refresh(socket)
    if socket.assigns.subscription == pid, do: Loom.Subscription.ack(pid, cursor)
    {:noreply, socket}
  end

  def handle_info(
        {:loom_subscription_error, pid, error},
        %{assigns: %{subscription: pid}} = socket
      ),
      do: {:noreply, clear(socket, error)}

  def handle_info(_, socket), do: {:noreply, socket}

  defp refresh(socket) do
    with {:ok, access} <- Access.resolve(socket) do
      socket =
        if socket.assigns.access &&
             Actions.identity(socket.assigns.access) != Actions.identity(access),
           do: assign(socket, pending_action: nil, action_notice: nil),
           else: socket

      socket = assign(socket, access: access)

      case socket.assigns.live_action do
        :index -> load_runs(socket, access)
        :show -> load_run(socket, access)
      end
    else
      {:error, error} -> clear(socket, error)
    end
  end

  defp load_runs(socket, access) do
    p = socket.assigns.params
    opts = [after_id: p["after"], search: p["q"], limit: 20]

    opts =
      if p["status"] == "",
        do: opts,
        else: Keyword.put(opts, :status, Enum.find(statuses(), &(to_string(&1) == p["status"])))

    case Loom.list(access.instance, access.context, opts) do
      {:ok, page} ->
        assign(socket,
          error: nil,
          runs: page.workflows,
          next_cursor: page.next_cursor,
          has_more: page.has_more
        )

      {:error, error} ->
        clear(socket, error)
    end
  end

  defp load_run(socket, access) do
    p = socket.assigns.params

    with {:ok, run} <- Loom.get(access.instance, access.context, p["id"]),
         {:ok, page} <-
           Loom.events(access.instance, access.context, p["id"],
             after_sequence: p["event_after"],
             limit: 12
           ) do
      step =
        Enum.find(run.steps, &(&1.id == p["step"])) ||
          Enum.find(run.steps, &(&1.status in [:waiting_gate, :failed, :uncertain, :running])) ||
          List.first(run.steps)

      assign(socket,
        error: nil,
        run: run,
        actions: Actions.available(socket.assigns.resolver, access, run, step),
        selected: step,
        graph: Graph.layout(run.steps),
        events: page.events,
        event_cursor: page.next_cursor,
        event_more: page.has_more,
        page_title: "Loom · #{run.name}"
      )
      |> load_evidence(access, run, step)
    else
      {:error, error} -> clear(socket, error)
    end
  end

  defp load_evidence(socket, access, run, %{kind: :operation} = step) do
    attempt_id =
      case socket.assigns.params["attempt"] do
        "" ->
          case List.last(step.attempts) do
            nil -> nil
            attempt -> attempt.attempt_id
          end

        id ->
          id
      end

    if attempt_id do
      case Loom.attempt(access.instance, access.context, run.workflow_id, step.id, attempt_id) do
        {:ok, evidence} -> assign(socket, evidence: evidence, evidence_error: nil)
        {:error, %{code: :not_found}} -> assign(socket, evidence: nil, evidence_error: :not_found)
        {:error, error} -> clear(socket, error)
      end
    else
      assign(socket, evidence: nil, evidence_error: nil)
    end
  end

  defp load_evidence(socket, _, _, _), do: assign(socket, evidence: nil, evidence_error: nil)

  defp subscribe(%{assigns: %{live_action: :show, error: nil, run: run, access: access}} = socket)
       when not is_nil(run) do
    if connected?(socket) do
      case Loom.subscribe(access.instance, access.context, run.workflow_id,
             after_sequence: run.revision,
             interval: 250
           ) do
        {:ok, pid} -> assign(socket, subscription: pid)
        {:error, error} -> clear(socket, error)
      end
    else
      socket
    end
  end

  defp subscribe(socket), do: socket

  defp stop_subscription(socket) do
    if socket.assigns.subscription && Process.alive?(socket.assigns.subscription),
      do: GenServer.stop(socket.assigns.subscription, :normal)

    assign(socket, subscription: nil)
  catch
    :exit, _ -> assign(socket, subscription: nil)
  end

  defp clear(socket, error) do
    socket
    |> stop_subscription()
    |> assign(
      error: Map.get(error, :code, :unavailable),
      actions: [],
      pending_action: nil,
      action_notice: nil,
      run: nil,
      runs: [],
      selected: nil,
      evidence: nil,
      evidence_error: nil,
      graph: nil,
      events: [],
      has_more: false,
      event_more: false,
      access: nil,
      page_title: "Loom · Runs"
    )
  end

  defp valid_status(s) when s in @statuses, do: s
  defp valid_status(_), do: ""
  defp text(value, size) when is_binary(value), do: String.slice(value, 0, size)
  defp text(_, _), do: ""

  defp cursor(value) do
    case Integer.parse(text(value, 16)) do
      {n, ""} when n >= 0 and n <= 9_007_199_254_740_991 -> n
      _ -> 0
    end
  end

  def path(base, params) do
    query =
      params
      |> Enum.reject(fn {_, v} -> v in [nil, "", 0, "0"] end)
      |> Map.new()
      |> URI.encode_query()

    if query == "", do: base, else: base <> "?" <> query
  end

  def run_path(base, id, params \\ %{}),
    do:
      path(
        String.trim_trailing(base, "/") <> "/runs/" <> URI.encode(id, &URI.char_unreserved?/1),
        params
      )

  @impl true
  def render(assigns) do
    ~H"""
    <div class="loom-dashboard" id="loom-dashboard">
      <aside class="loom-sidebar">
        <.link navigate={@base_path} class="loom-brand"><.mark />
        <span>loom<span class="loom-brand-dot">.</span></span></.link>
        <div class="loom-workspace">
          <span class="loom-avatar">L</span><div>
            <strong>{if @access, do: @access.title, else: "Workspace"}</strong><small>Agent orchestration</small>
          </div>
        </div>
        <p class="loom-nav-label">OBSERVE</p>
        <nav aria-label="Dashboard navigation">
          <.link
            navigate={@base_path}
            class={["loom-nav-item", @params["status"] != "waiting_for_approval" && "is-active"]}
          ><.icon name="runs" /> Runs <span>↗</span></.link>
          <.link
            navigate={path(@base_path, %{"status" => "waiting_for_approval"})}
            class={["loom-nav-item", @params["status"] == "waiting_for_approval" && "is-active"]}
          ><.icon name="attention" /> Needs attention</.link>
        </nav>
        <div class="loom-sidebar-bottom">
          <span class="loom-live-dot"></span>
          Embedded in your product<p>Workflow operations</p>
        </div>
      </aside>
      <main class="loom-main">
        <header class="loom-topbar">
          <div>
            Workspace <span>/</span>
            <.link navigate={@base_path}>Runs</.link><span :if={@live_action == :show}>/ Run detail</span>
          </div><span class="loom-connection"><span class="loom-live-dot"></span><span class="loom-online-label">Live updates</span><span class="loom-offline-label">Reconnecting…</span></span>
        </header>
        <section class="loom-content">
          <div :if={@error} role="alert" class="loom-error">
            <.icon name="attention" /><h1>Run data unavailable</h1><p>{error_text(@error)}</p><.link
              navigate={@base_path}
              class="loom-button"
            >Return to runs</.link>
          </div>
          <.runs
            :if={is_nil(@error) && @live_action == :index}
            runs={@runs}
            params={@params}
            base={@base_path}
            next_cursor={@next_cursor}
            has_more={@has_more}
          />
          <p
            :if={@action_notice && !@error}
            id="action-notice"
            role="status"
            class="loom-action-notice"
          >
            {@action_notice}
          </p>
          <.operator_actions
            :if={is_nil(@error) && @run}
            run={@run}
            selected={@selected}
            actions={@actions}
            pending={@pending_action}
          />
          <.detail
            :if={is_nil(@error) && @run}
            run={@run}
            selected={@selected}
            graph={@graph}
            events={@events}
            base={@base_path}
            params={@params}
            event_more={@event_more}
            event_cursor={@event_cursor}
            evidence={@evidence}
            evidence_error={@evidence_error}
          />
        </section>
        <footer class="loom-footer">
          LOOM ENGINE
          <span>Workflows, with context.</span><span>Control API · Events &amp; Query API</span>
        </footer>
      </main>
    </div>
    """
  end
end
