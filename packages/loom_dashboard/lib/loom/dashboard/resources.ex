defmodule Loom.Dashboard.Resources do
  @moduledoc false
  use Phoenix.Component
  alias Loom.Dashboard.{Budget, Capacity, Components, Live, OutstandingCapacity, RunsView}

  @context ~w(workspace from to q status columns budget batch capacity outstanding)
  def workflow_path(base, params),
    do:
      Live.path(String.trim_trailing(base, "/") <> "/workflows", Map.take(params, ["workspace"]))

  def execution_path(base, params),
    do:
      Live.path(
        String.trim_trailing(base, "/") <> "/execution",
        Map.take(params, @context ++ ~w(resource_tab capacity outstanding))
      )

  def tab(params) do
    cond do
      params["resource_tab"] in ~w(workers sandboxes capacity) -> params["resource_tab"]
      params["capacity"] not in [nil, ""] or params["outstanding"] not in [nil, ""] -> "capacity"
      true -> "workers"
    end
  end

  def title("workers"), do: "Workers"
  def title("sandboxes"), do: "Sandboxes"
  def title("capacity"), do: "Capacity and limits"

  def load(socket, access) do
    socket =
      assign(socket,
        resources: read(Loom.resources(access.instance, access.context)),
        run: nil,
        error: nil,
        page_title:
          "Loom · #{if socket.assigns.live_action == :workflows, do: "Workflows", else: title(tab(socket.assigns.params))}"
      )

    if socket.assigns.live_action == :execution do
      socket =
        assign(socket,
          executor_inventory:
            if(tab(socket.assigns.params) == "workers",
              do: read(Loom.executors(access.instance, access.context))
            ),
          telemetry:
            if(tab(socket.assigns.params) == "capacity",
              do: read(Loom.telemetry(access.instance, access.context))
            )
        )

      socket =
        if tab(socket.assigns.params) == "capacity",
          do: cohort(socket, access),
          else: assign(socket, aggregate: nil, cohort_error: nil)

      socket
      |> control(access, :capacity, Capacity, "capacity")
      |> control(access, :outstanding, OutstandingCapacity, "outstanding")
      |> pending_budget(access)
    else
      assign(socket, executor_inventory: nil, telemetry: nil, aggregate: nil, cohort_error: nil)
    end
  end

  defp pending_budget(socket, access) do
    if RunsView.pending_control?(socket.assigns.budget, socket.assigns.params["budget"]),
      do: Budget.load(socket, access),
      else: Budget.reset(socket)
  end

  defp control(socket, access, key, module, receipt) do
    if tab(socket.assigns.params) == "capacity" or
         RunsView.pending_control?(socket.assigns[key], socket.assigns.params[receipt]),
       do: module.load(socket, access),
       else: module.reset(socket)
  end

  defp cohort(socket, access) do
    p = socket.assigns.params

    result =
      with {:ok, from} <- time(p["from"]),
           {:ok, before} <- time(p["to"]),
           true <- from < before do
        opts =
          [
            search: p["q"],
            include_execution: true,
            created_from_unix_ms: from,
            created_before_unix_ms: before
          ] ++ socket.assigns.collection_options.limits

        opts =
          if p["status"] in [nil, ""],
            do: opts,
            else: Keyword.put(opts, :status, String.to_existing_atom(p["status"]))

        Loom.aggregate(access.instance, access.context, opts)
      else
        _ -> {:error, %{code: :invalid_time_range}}
      end

    case result do
      {:ok, aggregate} -> assign(socket, aggregate: aggregate, cohort_error: nil)
      {:error, e} -> assign(socket, aggregate: nil, cohort_error: e.code)
    end
  end

  defp time(value) do
    value = if byte_size(value) == 16, do: value <> ":00", else: value

    case NaiveDateTime.from_iso8601(value) do
      {:ok, t} -> {:ok, t |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:millisecond)}
      _ -> :error
    end
  end

  defp read({:ok, value}), do: value
  defp read({:error, error}), do: %{status: error.code}

  defp message(:not_configured),
    do:
      "The host has not configured a service resource catalog. Registry and sandbox observations are unavailable."

  defp message(:forbidden), do: "Service resources are not shared by host policy."

  defp message(:invalid_response),
    do: "The host resource report is invalid or exceeds the observation limit."

  defp message(_), do: "Service resource observations are unavailable."
  defp label(v), do: v |> to_string() |> String.replace("_", " ") |> String.capitalize()

  defp run_path(base, params, sandbox),
    do:
      Live.run_path(
        base,
        sandbox.workflow_id,
        Map.merge(Map.take(params, ["workspace"]), %{
          "step" => sandbox.step_id,
          "attempt" => sandbox.attempt_id
        })
      )

  attr(:action, :atom, required: true)
  attr(:resources, :map, required: true)
  attr(:inventory, :any, default: nil)
  attr(:telemetry, :any, default: nil)
  attr(:aggregate, :any, default: nil)
  attr(:cohort_error, :any, default: nil)
  attr(:capacity, :map, required: true)
  attr(:outstanding, :map, required: true)
  attr(:params, :map, required: true)
  attr(:base, :string, required: true)

  def page(assigns) do
    execution = (assigns.aggregate && Map.get(assigns.aggregate, :execution)) || %{}

    assigns =
      assign(assigns,
        tab: tab(assigns.params),
        context_keys: @context,
        active: get_in(execution, [:local, :active]),
        held: get_in(execution, [:outstanding_reservations, :held]),
        queued: get_in(execution, [:local, :queued])
      )

    ~H"""
    <div id={if @action == :workflows, do: "workflows-page", else: "execution-page"}>
      <div class="loom-heading">
        <div>
          <h1>{if @action == :workflows, do: "Workflows", else: title(@tab)}</h1>
          <p class="loom-muted">
            {if @action == :workflows,
              do: "Code defines the work. Loom makes it visible.",
              else: description(@tab)}
          </p>
        </div>
        <div class="loom-runs-tools">
          <.link
            :if={@action == :execution}
            id="execution-back-runs"
            class="loom-back"
            patch={Live.path(@base, @params |> Map.take(@context_keys) |> Map.put("view", "all"))}
          >← Back to runs</.link>
          <.link
            id="resources-refresh"
            class="loom-button"
            patch={
              if @action == :workflows,
                do: workflow_path(@base, @params),
                else: execution_path(@base, @params)
            }
          >Refresh</.link>
        </div>
      </div>
      <div
        :if={@resources.status == :available}
        id="service-identity"
        class="loom-resource-identity loom-scope-strip"
      >
        <p :for={service <- @resources.services}>
          <strong>{service.application_name}</strong><span>Environment: {service.environment}</span>
        </p>
        <p class="loom-muted">
          Report: {label(@resources.freshness)} · {Components.timestamp(
            @resources.observed_at_unix_ms
          )} · Expires after {Components.duration(@resources.stale_after_ms)}.
        </p>
        <p :if={@resources.services == []} class="loom-muted">
          No service application/environment mapping is shared for this scope.
        </p>
      </div>
      <p :if={@resources.status != :available} id="resources-status" class="loom-muted" role="status">
        {message(@resources.status)}
      </p>
      <nav
        :if={@action == :execution}
        id="execution-tabs"
        class="loom-view-tabs"
        aria-label="Execution views"
      >
        <.link
          :for={
            {tab, name} <- [
              {"workers", "Workers"},
              {"sandboxes", "Sandboxes"},
              {"capacity", "Capacity"}
            ]
          }
          id={"execution-tab-#{tab}"}
          patch={execution_path(@base, Map.put(@params, "resource_tab", tab))}
          aria-current={if @tab == tab, do: "page"}
          class={[@tab == tab && "is-active"]}
        >{name}</.link>
      </nav>
      <div :if={@action == :workflows && @resources.status == :available}>
        <div :if={@resources.workflows == []} id="workflows-empty" class="loom-panel loom-empty">
          <Components.icon name="workflows" /><h2>No workflow definitions shared</h2>
          <p>Your host can publish registered definitions and their input contracts here.</p>
        </div>
        <div id="workflow-library" class="loom-library-grid">
          <.workflow_card
            :for={workflow <- @resources.workflows}
            workflow={workflow}
            resources={@resources}
            base={@base}
            params={@params}
          />
        </div>
        <p class="loom-surface-note">
          Definitions are authored and registered by the host. Linked runs are a verified sample across all run dates.
        </p>
      </div>
      <.worker_summary
        :if={@action == :execution && @tab == "workers" && @inventory}
        inventory={@inventory}
      />
      <Components.executors
        :if={@action == :execution && @tab == "workers" && @inventory}
        inventory={@inventory}
      />
      <section :if={@action == :execution && @tab == "sandboxes"} id="sandbox-observations">
        <p class="loom-muted">
          External resources mapped to readable attempts. A stop or cleanup request is not evidence that the resource was removed. Runner names do not prove isolation or network policy.
        </p>
        <div :if={@resources.status == :available}>
          <div :if={@resources.sandboxes == []} id="sandboxes-empty" class="loom-panel loom-empty">
            <Components.icon name="sandbox" /><h2>No sandbox observations</h2><p>
              No authorized sandbox mappings are reported. This does not establish that no sandboxes exist.
            </p>
          </div>
          <div :if={@resources.sandboxes != []} class="loom-library-grid" id="sandbox-cards">
            <article
              :for={sandbox <- Enum.take(@resources.sandboxes, 6)}
              class="loom-panel loom-sandbox-card"
            >
              <header>
                <span class="loom-mini-icon"><Components.icon name="sandbox" /></span><span class={"loom-badge health-#{sandbox.state}"}>{label(
                  sandbox.state
                )}</span>
              </header>
              <h2>{sandbox[:display_name] || sandbox.provider}</h2><p class="loom-mono">
                {sandbox.sandbox_id}
              </p>
              <dl class="loom-resource-facts">
                <dt>Host</dt><dd>{sandbox.provider}</dd><dt>Region</dt><dd>
                  {sandbox[:region] || "—"}
                </dd><dt>
                  Cleanup
                </dt><dd>{label(sandbox.cleanup)}</dd><dt>Observation</dt><dd>
                  {label(sandbox.freshness)}
                </dd>
              </dl>
              <footer>
                <.link navigate={run_path(@base, @params, sandbox)} title={sandbox.attempt_id}>{sandbox.step_id} · inspect attempt ↗</.link>
              </footer>
            </article>
          </div>
          <div
            class="loom-panel loom-table-scroll"
            tabindex="0"
            role="region"
            aria-label="Sandbox observations"
          >
            <div class="loom-panel-title">
              <h2>Resource observations</h2><span>Host-reported measurements</span>
            </div>
            <table class="loom-table" id="sandboxes-table">
              <thead>
                <tr>
                  <th>Sandbox</th><th>CPU reported</th><th>Memory reported</th><th>Lifecycle</th><th>
                    Cleanup evidence
                  </th><th>Observed</th>
                </tr>
              </thead>
              <tbody>
                <tr :if={@resources.sandboxes == []}>
                  <td colspan="6" class="loom-muted">No host resource measurements reported.</td>
                </tr>
                <tr :for={sandbox <- @resources.sandboxes}>
                  <td>
                    <.link navigate={run_path(@base, @params, sandbox)}>{sandbox.sandbox_id}</.link><small>{sandbox.provider}</small>
                  </td>
                  <td>
                    {if is_integer(sandbox[:cpu_millicores]),
                      do: "#{Float.round(sandbox.cpu_millicores / 1000, 3)} cores",
                      else: "—"}
                  </td>
                  <td>
                    {if is_integer(sandbox[:memory_bytes]),
                      do: "#{Float.round(sandbox.memory_bytes / 1_048_576, 1)} MiB",
                      else: "—"}
                  </td>
                  <td>
                    {label(sandbox.state)}<small :if={sandbox.freshness != :fresh}>Last report: {label(
                      sandbox.reported_state
                    )}</small>
                  </td>
                  <td>
                    {label(sandbox.cleanup)}<small :if={sandbox.freshness != :fresh}>Last report: {label(
                      sandbox.reported_cleanup
                    )}</small>
                  </td>
                  <td>
                    {label(sandbox.freshness)}<small>{Components.timestamp(
                      sandbox.observed_at_unix_ms
                    )}</small>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </div>
      </section>
      <section :if={@action == :execution && @tab == "capacity"} id="execution-capacity-view">
        <p class="loom-muted">
          Admission controls apply to the entire Loom instance. Pausing admission does not cancel running work or confirm external cleanup.
        </p>
        <div class="loom-control-grid">
          <Capacity.panel state={@capacity} receipt_id={@params["capacity"]} observed={@active} />
          <OutstandingCapacity.panel
            state={@outstanding}
            receipt_id={@params["outstanding"]}
            observed={@held}
          />
          <section class="loom-panel loom-capacity loom-queue-card">
            <header>
              <div>
                <h2>Waiting for a worker</h2><p class="loom-muted">Selected run cohort</p>
              </div><span class="loom-mini-icon"><Components.icon name="limits" /></span>
            </header>
            <div class="loom-capacity-value">
              {if is_integer(@queued), do: @queued, else: "—"}<small>queued locally</small>
            </div>
            <p class="loom-capacity-observation">
              {if @aggregate,
                do: "#{@aggregate.total} matching runs",
                else: "Run observations unavailable"}
            </p>
            <p class="loom-muted">
              Cohort counts do not establish instance-wide utilization or remaining headroom.
            </p>
            <footer>
              <.link patch={
                Live.path(@base, @params |> Map.take(@context_keys) |> Map.put("view", "all"))
              }>Inspect waiting work →</.link>
            </footer>
          </section>
        </div>
        <section class="loom-panel loom-limit-policies">
          <div class="loom-panel-title">
            <h2>Admission policies</h2><span>Native controls · instance scope</span>
          </div>
          <div class="loom-table-scroll" tabindex="0" role="region" aria-label="Admission policies">
            <table class="loom-table">
              <thead>
                <tr>
                  <th>Policy</th><th>Scope</th><th>Allowance</th><th>Current evidence</th>
                </tr>
              </thead><tbody>
                <tr>
                  <td>Local worker starts</td><td>All workspaces</td><td>
                    {if @capacity.snapshot, do: @capacity.snapshot.max_workers, else: "—"} workers
                  </td><td>
                    <span class="loom-badge">{if @capacity.snapshot,
                      do: if(@capacity.snapshot.paused, do: "Paused", else: "Open"),
                      else: "Unavailable"}</span>
                  </td>
                </tr>
                <tr>
                  <td>Outstanding operations</td><td>All workspaces</td><td>
                    {if @outstanding.snapshot,
                      do:
                        if(@outstanding.snapshot.max_outstanding == :null,
                          do: "Unlimited",
                          else: @outstanding.snapshot.max_outstanding
                        ),
                      else: "—"}
                  </td><td>
                    <span class="loom-badge">{if @outstanding.snapshot,
                      do: if(@outstanding.snapshot.admission_closed, do: "Closed", else: "Open"),
                      else: "Unavailable"}</span>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </section>
        <p class="loom-control-note">
          <strong>Capacity is a control, not a retry.</strong>
          Changes apply to new admissions. They do not replay denied work, change host-owned pool limits or confirm external cleanup.
        </p>
        <details class="loom-resource-cohort loom-evidence-disclosure" id="capacity-cohort-details">
          <summary>Inspect selected run cohort · operations and reservations</summary>
          <p :if={@aggregate} id="execution-cohort-total">
            Matching runs: <strong>{@aggregate.total}</strong>
          </p>
          <p class="loom-muted">
            Runs created from {@params["from"]} to {@params["to"]} UTC{if @params["q"] != "",
              do: " · Search: #{@params["q"]}"}{if @params["status"] != "",
              do: " · Status: #{@params["status"]}"}.
            <.link patch={
              Live.path(@base, @params |> Map.take(@context_keys) |> Map.put("view", "all"))
            }>Change run filters →</.link>
          </p>
          <p :if={@cohort_error} role="status" id="execution-cohort-error">
            Run cohort observations are unavailable. Instance controls and host resource observations are independent of this cohort.
          </p>
          <Components.execution
            :if={@aggregate && Map.has_key?(@aggregate, :execution)}
            execution={@aggregate.execution}
          />
        </details>
        <Components.api_telemetry :if={@telemetry} telemetry={@telemetry} />
      </section>
    </div>
    """
  end

  defp description("workers"), do: "See who can execute work, and how fresh that knowledge is."
  defp description("sandboxes"), do: "The execution environment, attached to its evidence."

  defp description("capacity"),
    do: "Make waiting explainable. Keep controls in their owning scope."

  defp activity(workflow, now) do
    start = now - 86_400_000

    counts =
      for n <- 0..23 do
        Enum.count(workflow.runs, fn run ->
          at = run[:created_at_unix_ms]
          is_integer(at) and at >= start + n * 3_600_000 and at < start + (n + 1) * 3_600_000
        end)
      end

    max = max(Enum.max(counts), 1)

    for {count, n} <- Enum.with_index(counts),
        do: %{x: n * 12, height: count / max * 29, count: count}
  end

  attr(:workflow, :map, required: true)
  attr(:resources, :map, required: true)
  attr(:base, :string, required: true)
  attr(:params, :map, required: true)

  def workflow_card(assigns) do
    assigns =
      assign(assigns,
        bars: activity(assigns.workflow, assigns.resources.as_of_unix_ms),
        identity:
          Base.url_encode64(
            Jason.encode!([assigns.workflow.registry_id, assigns.workflow.definition_version]),
            padding: false
          )
      )

    ~H"""
    <article
      class="loom-panel loom-registry-entry loom-workflow-card"
      data-registry={@workflow.registry_id}
    >
      <header>
        <span class="loom-mini-icon"><Components.icon name="workflows" /></span>
        <span class="loom-badge">{case @resources.services do
          [service] -> service.application_name
          _ -> "Host catalog"
        end}</span>
      </header>
      <h2>{@workflow.name}</h2>
      <p class="loom-workflow-description">
        {@workflow[:description] ||
          "Registered workflow with #{length(@workflow.operations)} operations. Inspect its version, policies and input contract."}
      </p>
      <div class="loom-workflow-activity">
        <svg
          viewBox="0 0 288 32"
          preserveAspectRatio="none"
          role="img"
          aria-label="Hourly creation counts in the host's linked run sample, last 24 hours"
        >
          <rect
            :for={bar <- @bars}
            x={bar.x}
            y={32 - max(bar.height, 2)}
            width="8"
            height={max(bar.height, 2)}
            class={if bar.count == 0, do: "is-empty"}
          >
            <title>{bar.count} linked runs</title>
          </rect>
        </svg><small>Linked sample · last 24 hours</small>
      </div>
      <div class="loom-workflow-version">
        <span>v{@workflow.definition_version}</span><small>{if @workflow.freshness == :fresh,
          do: "Registered",
          else: "Registration report: #{label(@workflow.freshness)}"}</small>
      </div>
      <footer>
        <span>{if is_integer(@workflow[:step_count]),
          do: "#{@workflow.step_count} steps",
          else: "#{length(@workflow.operations)} operations"} · {if is_integer(
                                                                      @workflow[:gate_count]
                                                                    ),
                                                                    do:
                                                                      "#{@workflow.gate_count} #{if @workflow.gate_count == 1, do: "gate", else: "gates"}",
                                                                    else:
                                                                      "#{length(@workflow.policy_refs)} policies"}</span>
        <.link
          :if={@workflow.runs != []}
          navigate={
            Live.run_path(@base, hd(@workflow.runs).workflow_id, Map.take(@params, ["workspace"]))
          }
        >Inspect run →</.link>
      </footer>
      <details
        class="loom-resource-schema"
        id={"registry-schema-" <> @identity}
        phx-mounted={Phoenix.LiveView.JS.ignore_attributes("open")}
      >
        <summary>Definition identity &amp; input schema</summary>
        <dl class="loom-resource-facts">
          <dt>Registry ID</dt><dd>{@workflow.registry_id}</dd><dt>Policy version</dt><dd>
            {@workflow.policy_version}
          </dd><dt>Operations</dt><dd>
            <span :for={op <- @workflow.operations}>{op.name} · {op.version}<br /></span>
          </dd><dt>Policy references</dt><dd>{Enum.join(@workflow.policy_refs, ", ")}</dd>
        </dl>
        <p class="loom-muted">Definition digest</p><code>{@workflow.definition_digest}</code>
        <Components.json_code
          :if={Map.has_key?(@workflow, :input_schema)}
          value={@workflow.input_schema}
        />
        <p :if={!Map.has_key?(@workflow, :input_schema)}>No input schema reported.</p>
        <div class="loom-resource-runs">
          <h3>Linked runs</h3>
          <p :if={@workflow.runs == []}>No matching readable runs in the host's linked sample.</p>
          <p :for={run <- @workflow.runs}>
            <.link navigate={Live.run_path(@base, run.workflow_id, Map.take(@params, ["workspace"]))}>{run.host_run_id}</.link><Components.badge status={
              run.status
            } />
          </p>
        </div>
        <p class="loom-surface-note">
          Reported {Components.timestamp(@workflow.observed_at_unix_ms)} UTC · {label(
            @workflow.freshness
          )}
        </p>
      </details>
    </article>
    """
  end

  attr(:inventory, :map, required: true)

  def worker_summary(assigns) do
    rows = if assigns.inventory.status == :available, do: assigns.inventory.executors, else: []
    assigns = assign(assigns, rows: rows, available: assigns.inventory.status == :available)

    ~H"""
    <div class="loom-stats" id="worker-summary">
      <div class="loom-stat">
        <span>Reported workers</span><strong>{if @available, do: length(@rows), else: "—"}</strong><small>Authorized host inventory</small>
      </div>
      <div class="loom-stat">
        <span>Fresh observations</span><strong>{if @available,
          do: Enum.count(@rows, &(&1.freshness == :fresh)),
          else: "—"}</strong><small>Within the report's freshness window</small>
      </div>
      <div class="loom-stat">
        <span>Healthy</span><strong>{if @available,
          do: Enum.count(@rows, &(&1.health == :healthy)),
          else: "—"}</strong><small>Current reported health</small>
      </div>
      <div class="loom-stat">
        <span>Needs review</span><strong>{if @available,
          do: Enum.count(@rows, &(&1.health != :healthy)),
          else: "—"}</strong><small>Degraded, unhealthy or unknown</small>
      </div>
    </div>
    """
  end
end
