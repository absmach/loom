defmodule DashboardHost.Service do
  @moduledoc "Optional local sample API on the dashboard's existing coordinator."
  @operations ["sample.draft", "sample.review"]
  @worker_actions [
    :worker_discover,
    :worker_presence,
    :worker_pending,
    :worker_claim,
    :worker_start,
    :worker_heartbeat,
    :worker_complete,
    :worker_status
  ]

  def enabled?, do: Application.get_env(:dashboard_host, :service) != nil

  def operations do
    if enabled?() do
      Map.new(
        @operations,
        &{{&1, "1"},
         %{
           module: __MODULE__,
           options: %{},
           dispatch: :remote,
           effect: :idempotent_mutation,
           reserve_microunits: 0
         }}
      )
    else
      %{}
    end
  end

  def workflows do
    base = Loom.Testing.fixture()

    steps =
      Enum.map(base.steps, fn
        %{operation: "fixture.draft"} = step -> %{step | operation: "sample.draft"}
        %{operation: "fixture.review"} = step -> %{step | operation: "sample.review"}
        step -> step
      end)

    base = %{base | steps: steps, limits: %{base.limits | max_duration_ms: 3_600_000}}

    %{
      {"compose-sample", "1"} => %{base | name: "compose-sample"},
      {"compose-smoke", "1"} => %{base | name: "compose-smoke", steps: Enum.take(steps, 2)}
    }
  end

  def children do
    if options = Application.get_env(:dashboard_host, :service) do
      # Validate before opening the listener. Re-read on each request for revocation.
      credentials!(options)

      [
        {Loom.Server,
         [
           instance: DashboardHost.Loom,
           http: options[:http],
           workflows: workflows(),
           authenticate: &authenticate/1
         ]}
      ]
    else
      []
    end
  end

  def authenticate(token) do
    options = Application.fetch_env!(:dashboard_host, :service)
    {app, worker} = credentials!(options)

    cond do
      Plug.Crypto.secure_compare(token, app) -> principal(:application)
      Plug.Crypto.secure_compare(token, worker) -> principal(:worker)
      true -> :error
    end
  rescue
    _ -> :error
  end

  defp credentials!(options) do
    {:ok, app} = DashboardHost.Secrets.read_private(options[:app_token_file])
    {:ok, worker} = DashboardHost.Secrets.read_private(options[:worker_token_file])
    app = String.trim(app)
    worker = String.trim(worker)
    true = byte_size(app) >= 32 and byte_size(worker) >= 32 and app != worker
    {app, worker}
  end

  defp principal(role) do
    context = if role == :worker, do: worker_context(), else: DashboardHost.Demo.context()
    {:ok, %{context: context, workflows: Map.keys(workflows()), roles: [role]}}
  end

  def worker_context do
    %{
      DashboardHost.Demo.context()
      | actor: %{id: "sample-worker", authority_ref: "compose-worker"}
    }
  end

  def authorize_worker(action, context, resource) do
    operation = Map.get(resource, :operation)

    if enabled?() and context == worker_context() and action in @worker_actions and
         (operation == nil or operation in @operations), do: :allow, else: :deny
  end

  def submit_sample do
    id = "sample-" <> Base.encode16(:crypto.strong_rand_bytes(12), case: :lower)

    command =
      Loom.Workflow.submission(workflows()[{"compose-sample", "1"}], id, id, %{"mode" => "text"})

    {:ok, %{workflow_id: workflow_id}} =
      Loom.submit(DashboardHost.Loom, DashboardHost.Demo.context(), command)

    workflow_id
  end
end
