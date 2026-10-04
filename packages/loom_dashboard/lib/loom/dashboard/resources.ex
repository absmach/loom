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
    assigns = assign(assigns, tab: tab(assigns.params), context_keys: @context)

    ~H"""
    <div id={if @action == :workflows, do: "workflows-page", else: "execution-page"}>
      <.link
        :if={@action == :execution}
        id="execution-back-runs"
        class="loom-back"
        patch={Live.path(@base, @params |> Map.take(@context_keys) |> Map.put("view", "all"))}
      >← Back to runs</.link>
      <div class="loom-heading">
        <div>
          <h1>{if @action == :workflows, do: "Workflows", else: title(@tab)}</h1>
          <p class="loom-muted">
            {if @action == :workflows,
              do: "Registered definitions and versions shared by your host.",
              else: "Worker observations, sandbox mappings and admission capacity."}
          </p>
        </div>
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
      <div :if={@resources.status == :available} id="service-identity" class="loom-resource-identity">
        <p :for={service <- @resources.services}>
          <strong>{service.application_name}</strong><span>Environment: {service.environment}</span>
        </p>
        <p class="loom-muted">
          Host report: {label(@resources.freshness)} · {Components.timestamp(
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
        <p class="loom-muted">
          Read-only catalog. Definitions are authored and registered by the host. Linked runs are a verified sample supplied by the host, across all run dates.
        </p>
        <p :if={@resources.workflows == []} id="workflows-empty">
          No workflow definitions are shared in this report.
        </p>
        <section
          :for={workflow <- @resources.workflows}
          class="loom-panel loom-registry-entry"
          data-registry={workflow.registry_id}
        >
          <div class="loom-panel-title">
            <h2>{workflow.name}</h2><span>Version {workflow.definition_version}</span>
          </div>
          <div class="loom-resource-body">
            <p class="loom-muted">
              {label(workflow.freshness)} · Reported {Components.timestamp(
                workflow.observed_at_unix_ms
              )}
            </p>
            <dl class="loom-resource-facts">
              <dt>Registry ID</dt><dd>{workflow.registry_id}</dd><dt>Policy version</dt><dd>
                {workflow.policy_version}
              </dd>
              <dt>Operations</dt><dd>
                <span :for={op <- workflow.operations}>{op.name} · {op.version}<br /></span><span :if={
                  workflow.operations == []
                }>None reported</span>
              </dd>
              <dt>Policy references</dt><dd>
                {if workflow.policy_refs == [],
                  do: "None reported",
                  else: Enum.join(workflow.policy_refs, ", ")}
              </dd>
            </dl>
            <details
              class="loom-resource-schema"
              id={"registry-schema-" <> Base.url_encode64(Jason.encode!([workflow.registry_id, workflow.definition_version]), padding: false)}
              phx-mounted={Phoenix.LiveView.JS.ignore_attributes("open")}
            >
              <summary>Definition identity &amp; input schema</summary>
              <p class="loom-muted">Definition digest</p><code>{workflow.definition_digest}</code>
              <pre :if={Map.has_key?(workflow, :input_schema)}>{Jason.encode!(workflow.input_schema, pretty: true)}</pre>
              <p :if={!Map.has_key?(workflow, :input_schema)}>No input schema reported.</p>
            </details>
            <div class="loom-resource-runs">
              <h3>Linked runs</h3>
              <p :if={workflow.runs == []} class="loom-muted">
                No matching readable runs in the host's linked sample.
              </p>
              <p :for={run <- workflow.runs}>
                <.link navigate={
                  Live.run_path(@base, run.workflow_id, Map.take(@params, ["workspace"]))
                }>{run.host_run_id}</.link> <Components.badge status={run.status} />
              </p>
            </div>
          </div>
        </section>
      </div>
      <Components.executors
        :if={@action == :execution && @tab == "workers" && @inventory}
        inventory={@inventory}
      />
      <section :if={@action == :execution && @tab == "sandboxes"} id="sandbox-observations">
        <p class="loom-muted">
          External resources mapped to readable attempts. A stop or cleanup request is not evidence that the resource was removed. Runner names do not prove isolation or network policy.
        </p>
        <div :if={@resources.status == :available}>
          <p :if={@resources.sandboxes == []} id="sandboxes-empty">
            No authorized sandbox mappings are reported. This does not establish that no sandboxes exist.
          </p>
          <div
            :if={@resources.sandboxes != []}
            class="loom-panel loom-table-scroll"
            tabindex="0"
            role="region"
            aria-label="Sandbox observations"
          >
            <table class="loom-table" id="sandboxes-table">
              <thead>
                <tr>
                  <th>Sandbox / provider</th><th>Attempt</th><th>Current state</th><th>Cleanup</th><th>
                    Observation
                  </th>
                </tr>
              </thead>
              <tbody>
                <tr :for={sandbox <- @resources.sandboxes}>
                  <td>{sandbox.sandbox_id}<small>{sandbox.provider}</small></td>
                  <td>
                    <.link navigate={run_path(@base, @params, sandbox)}>{sandbox.step_id}</.link><small>{sandbox.attempt_id}</small>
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
        <Capacity.panel state={@capacity} receipt_id={@params["capacity"]} />
        <OutstandingCapacity.panel state={@outstanding} receipt_id={@params["outstanding"]} />
        <div class="loom-resource-cohort">
          <h2>Selected run cohort</h2>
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
        </div>
        <Components.api_telemetry :if={@telemetry} telemetry={@telemetry} />
      </section>
    </div>
    """
  end
end
