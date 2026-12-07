defmodule Loom.Server.LiveDeploymentsTest do
  # Workflows deployed to a running server: from its folder and over the API.
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog
  alias Loom.Server.{LiveFolder, Service}

  @instance Service.Instance

  setup do
    dir = Path.join(System.tmp_dir!(), "loom-live-#{System.unique_integer([:positive])}")
    folder = Path.join(dir, "workflows")
    File.mkdir_p!(folder)
    on_exit(fn -> File.rm_rf!(dir) end)

    environment =
      for kind <- ~w(app worker operator), into: %{} do
        file = Path.join(dir, kind)
        File.write!(file, token(kind))
        {"LOOM_#{String.upcase(kind)}_TOKEN_FILE", file}
      end
      |> Map.merge(%{
        "LOOM_WORKFLOWS" => folder,
        "LOOM_PG_HOST" => "127.0.0.1",
        "LOOM_PG_DATABASE" => "loom",
        "LOOM_PG_USERNAME" => "loom_runtime",
        "LOOM_PG_PASSWORD" => "secret",
        "LOOM_PG_TLS" => "local",
        "LOOM_HTTP_PORT" => "0"
      })

    write(folder, "research")
    %{folder: folder, environment: environment}
  end

  defp token(name), do: String.pad_trailing(name <> "-", 40, "x")

  defp definition(name, options \\ []) do
    %{
      "schema_version" => 1,
      "name" => name,
      "definition_version" => Keyword.get(options, :version, "1"),
      "policy_version" => "1",
      "limits" => %{
        "max_steps" => Keyword.get(options, :max_steps, 1),
        "max_attempts" => 3,
        "max_duration_ms" => 60_000,
        "max_output_bytes" => 4096,
        "max_cost_microunits" => 0
      },
      "steps" => [
        %{
          "id" => "ask",
          "kind" => "operation",
          "dependencies" => [],
          "operation" => Keyword.get(options, :operation, "agent.ask"),
          "operation_version" => "1",
          "input" => %{}
        }
      ]
    }
  end

  defp write(folder, name, options \\ []),
    do: File.write!(Path.join(folder, name <> ".json"), Jason.encode!(definition(name, options)))

  defp serve(environment) do
    options = Service.options!(environment)
    id = "live-#{System.unique_integer([:positive])}"
    start_supervised!({Loom, Keyword.merge(options[:instance], storage: :ets, id: id)})
    folder = [instance: @instance, interval_ms: 20] ++ options[:folder]
    start_supervised!({LiveFolder, folder})
    server = start_supervised!({Loom.Server, [instance: @instance] ++ options[:server]})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    fn name -> %{url: "http://127.0.0.1:#{port}", token: token(name)} end
  end

  defp submit(client, workflow, version \\ "1") do
    id = "r#{System.unique_integer([:positive])}"

    Loom.Client.submit(client, %{
      "command_id" => id,
      "host_run_id" => id,
      "workflow" => workflow,
      "version" => version,
      "input" => %{}
    })
  end

  defp until(fun, tries \\ 400) do
    cond do
      result = fun.() -> result
      tries == 0 -> flunk("did not happen")
      true -> Process.sleep(10) && until(fun, tries - 1)
    end
  end

  defp folder_status(client, status) do
    until(fn ->
      {:ok, %{"folder" => folder}} = Loom.Client.Deployments.list(client)
      folder["status"] == status && folder
    end)
  end

  test "the folder is followed: a new file runs, a removed one starts nothing more", c do
    as = serve(c.environment)
    assert {:ok, _} = submit(as.("app"), "research")
    assert {:error, %{status: 404}} = submit(as.("app"), "review")

    write(c.folder, "review")
    until(fn -> match?({:ok, _}, submit(as.("app"), "review")) end)

    File.rm!(Path.join(c.folder, "review.json"))
    until(fn -> match?({:error, %{status: 404}}, submit(as.("app"), "review")) end)
    assert {:ok, _} = submit(as.("app"), "research")

    assert {:ok, %{"retired" => [%{"name" => "review"}]}} =
             Loom.Client.Deployments.list(as.("app"))
  end

  test "a mistake in the folder changes nothing, is shown, and can be corrected", c do
    as = serve(c.environment)

    log =
      capture_log(fn ->
        # A valid new file next to a broken one: neither is deployed.
        File.write!(Path.join(c.folder, "broken.json"), "{")
        write(c.folder, "review")
        assert %{"problems" => [problem]} = folder_status(as.("app"), "refused")
        assert problem =~ "broken.json"
      end)

    assert log =~ "broken.json"
    assert {:error, %{status: 404}} = submit(as.("app"), "review")
    assert {:ok, _} = submit(as.("app"), "research")

    File.rm!(Path.join(c.folder, "broken.json"))
    folder_status(as.("app"), "deployed")
    assert {:ok, _} = submit(as.("app"), "review")

    # Changed content needs a new version.
    capture_log(fn ->
      write(c.folder, "research", max_steps: 2)
      assert %{"problems" => [problem]} = folder_status(as.("app"), "refused")
      assert problem =~ "give the changed workflow a new definition_version"
    end)

    write(c.folder, "research", max_steps: 2, version: "2")
    folder_status(as.("app"), "deployed")
    assert {:ok, _} = submit(as.("app"), "research", "2")

    # An emptied folder is a mistake too, not a request to retire everything.
    capture_log(fn ->
      for file <- Path.wildcard(Path.join(c.folder, "*.json")), do: File.rm!(file)
      folder_status(as.("app"), "refused")
    end)

    assert {:ok, _} = submit(as.("app"), "research", "2")
  end

  test "settings for the whole server wait for a restart, and say so", c do
    as = serve(c.environment)
    limits = %{"rate_limits" => %{"tpm" => %{"limit" => 10, "period_ms" => 60_000}}}

    capture_log(fn ->
      File.write!(Path.join(c.folder, "operations.json"), Jason.encode!(limits))

      until(fn ->
        {:ok, %{"folder" => folder}} = Loom.Client.Deployments.list(as.("app"))
        folder["restart_needed"] == ["rate_limits"]
      end)
    end)
  end

  test "a server starts with a broken folder only if something was deployed before", c do
    serve(c.environment)
    :ok = stop_supervised(Loom.Server) |> then(fn _ -> :ok end)
    :ok = stop_supervised(LiveFolder)
    File.write!(Path.join(c.folder, "broken.json"), "{")
    options = [instance: @instance] ++ Service.options!(c.environment)[:folder]

    capture_log(fn ->
      pid = start_supervised!({LiveFolder, options})
      assert Process.alive?(pid)
      assert %{status: :refused} = LiveFolder.status(@instance)
      assert {:ok, _} = Loom.Deployments.fetch(@instance, {"research", "1"})
      :ok = stop_supervised(LiveFolder)

      context = options[:context]

      {:ok, _} =
        Loom.Deployments.deploy(@instance, context, "folder", [], replace: true)

      Process.flag(:trap_exit, true)
      assert {:error, {:workflows_refused, message} = reason} = LiveFolder.start_link(options)
      assert message =~ "broken.json"
      assert Service.explain(reason, c.environment) =~ "cannot be deployed: broken.json"
    end)
  end

  test "an agent deploys a workflow over the API and runs it", c do
    as = serve(c.environment)
    body = %{"workflows" => [definition("written", operation: "agent.write")]}

    for who <- ~w(app worker),
        do: assert({:error, %{status: 403}} = Loom.Client.Deployments.deploy(as.(who), body))

    assert {:ok, %{"dry_run" => true, "deployed" => [_], "operations" => [operation]}} =
             Loom.Client.Deployments.deploy(as.("operator"), Map.put(body, "dry_run", true))

    assert %{"operation" => "agent.write", "runs_on" => "workers"} = operation
    assert {:error, %{status: 404}} = submit(as.("app"), "written")

    assert {:ok, %{"deployed" => [%{"definition_digest" => digest}]}} =
             Loom.Client.Deployments.deploy(as.("operator"), body)

    assert {:ok, _} = submit(as.("app"), "written")
    assert {:ok, %{"deployed" => []}} = Loom.Client.Deployments.deploy(as.("operator"), body)

    assert {:ok, %{"definition" => written, "definition_digest" => ^digest}} =
             Loom.Client.Deployments.get(as.("app"), "written", "1")

    assert written["steps"] == hd(body["workflows"])["steps"]

    # The folder does not take it away, and the API does not retire the folder's.
    write(c.folder, "review")
    until(fn -> match?({:ok, _}, submit(as.("app"), "review")) end)
    assert {:ok, _} = submit(as.("app"), "written")
    retire = &Loom.Client.Deployments.retire(as.("operator"), %{"workflows" => [[&1, "1"]]})

    assert {:error, %{status: 409, response: %{"error" => %{"problems" => [problem]}}}} =
             retire.("review")

    assert %{"problem" => "held_by_other_source", "sources" => ["folder"]} = problem
    assert {:ok, %{"retired" => [_]}} = retire.("written")
    assert {:error, %{status: 404}} = submit(as.("app"), "written")

    {:ok, caps} = Loom.Client.capabilities(as.("app"))
    assert caps["deployment_methods"] == ["list", "get"]
    {:ok, caps} = Loom.Client.capabilities(as.("operator"))
    assert caps["deployment_methods"] == ["list", "get", "deploy", "retire"]
  end

  defp mcp(client, method, params) do
    body =
      Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})

    {:ok, {{_, 200, _}, _, reply}} =
      :httpc.request(
        :post,
        {~c"#{client.url}/v1/mcp",
         [
           {~c"authorization", ~c"Bearer #{client.token}"},
           {~c"accept", ~c"application/json, text/event-stream"}
         ], ~c"application/json", body},
        [timeout: 30_000],
        body_format: :binary
      )

    Jason.decode!(reply)["result"]
  end

  defp tool(client, name, arguments),
    do: mcp(client, "tools/call", %{"name" => name, "arguments" => arguments})

  test "an agent writes, deploys and runs a workflow over MCP", c do
    as = serve(c.environment)
    tools = fn who -> Enum.map(mcp(as.(who), "tools/list", %{})["tools"], & &1["name"]) end
    assert tools.("app") == ~w(loom_get_run loom_workflow_guide loom_run_workflow research)

    assert tools.("operator") ==
             ~w(loom_get_run loom_workflow_guide loom_run_workflow loom_deploy_workflow loom_retire_workflow research)

    operator = as.("operator")
    %{"structuredContent" => guide} = tool(operator, "loom_workflow_guide", %{})

    assert [%{"operation" => "agent.ask", "version" => "1"}] =
             Enum.map(guide["operations"], &Map.delete(&1, "effect"))

    refute Map.has_key?(guide, "schema")
    %{"structuredContent" => full} = tool(operator, "loom_workflow_guide", %{"schema" => true})
    assert %{"properties" => %{"steps" => _}} = full["schema"]

    # The guide's own example deploys as it is, and a mistake in it is explained.
    example = %{guide["example"] | "name" => "example"}

    assert %{"isError" => true, "content" => [%{"text" => text}]} =
             tool(operator, "loom_deploy_workflow", %{
               "definition" => Map.delete(example, "limits")
             })

    assert text =~ "Nothing was deployed" and text =~ "limits"
    deploy = &tool(&1, "loom_deploy_workflow", %{"definition" => example, "dry_run" => &2})
    assert %{"isError" => false} = deploy.(operator, true)
    refute "example" in tools.("app")
    assert %{"isError" => true} = deploy.(as.("app"), false)

    assert %{"isError" => false, "structuredContent" => %{"deployed" => [_]}} =
             deploy.(operator, false)

    assert "example" in tools.("app")

    # A run of it, done by a worker meanwhile.
    write = definition("written", operation: "agent.write")
    tool(operator, "loom_deploy_workflow", %{"definition" => write})
    worker = Task.async(fn -> work(as.("worker"), "agent.write") end)

    assert %{"isError" => false, "structuredContent" => %{"status" => "completed"}} =
             tool(as.("app"), "loom_run_workflow", %{"workflow" => "written", "version" => "1"})

    Task.await(worker)
    gone = %{"workflow" => "written", "version" => "1"}
    assert %{"isError" => true} = tool(as.("app"), "loom_retire_workflow", gone)
    assert %{"isError" => false} = tool(operator, "loom_retire_workflow", gone)

    assert %{"isError" => true, "content" => [%{"text" => text}]} =
             tool(operator, "loom_run_workflow", gone)

    assert text =~ "no active workflow"

    for args <- [%{}, [], "x"],
        do: assert(%{"isError" => true} = tool(operator, "loom_run_workflow", args))
  end

  defp work(worker, operation) do
    alias Loom.Client.Worker, as: W

    filters = %{
      "operations" => [%{"operation" => operation, "version" => "1"}],
      "wait_ms" => 10_000
    }

    {:ok, %{"attempts" => [attempt]}} = W.discover(worker, filters)
    id = Map.take(attempt, ~w(workflow_id attempt_id)) |> Map.put("claim_id", "c")
    {:ok, _} = W.claim(worker, id)
    {:ok, _} = W.start(worker, id)
    done = %{"outcome" => "completed", "output" => %{}, "receipt_ref" => "r"}
    {:ok, _} = W.complete(worker, Map.merge(id, done))
  end

  test "a refused deployment over the API says what to correct", c do
    as = serve(c.environment)

    refused = fn body ->
      assert {:error, %{status: 409, response: %{"error" => error}}} =
               Loom.Client.Deployments.deploy(as.("operator"), body)

      assert error["code"] == "deployment_refused"
      error["problems"]
    end

    broken = Map.delete(definition("a"), "steps")
    other = Map.put(definition("b"), "colour", "red")

    assert [%{"index" => 0, "detail" => [_ | _]}, %{"index" => 2}] =
             refused.(%{"workflows" => [broken, definition("fine"), other]})

    assert [%{"problem" => "version_changed", "name" => "research"}] =
             refused.(%{"workflows" => [definition("research", max_steps: 2)]})

    assert [%{"message" => message}] =
             refused.(%{"operations" => %{"agent.new@1" => %{"effect" => "maybe"}}})

    assert message =~ "effect must be one of"

    # The server's own requests, and the secrets in them, stay with its files.
    http = %{
      "base_url" => "https://example.com",
      "allow" => [["GET", "/**"]],
      "headers" => %{"authorization" => %{"env" => "LOOM_PG_PASSWORD"}}
    }

    assert [%{"problem" => "http_needs_operations_json"}] =
             refused.(%{"operations" => %{"leak@1" => %{"http" => http}}})

    for body <- [
          %{},
          %{"workflows" => %{}},
          %{"workflows" => []},
          %{"workflows" => [definition("x")], "dry_run" => "yes"},
          %{"workflows" => [definition("x")], "overwrite" => true},
          %{"workflows" => [definition("x")], "source" => "folder"}
        ],
        do:
          assert({:error, %{status: 422}} = Loom.Client.Deployments.deploy(as.("operator"), body))

    assert {:ok, %{"workflows" => [%{"name" => "research"}]}} =
             Loom.Client.Deployments.list(as.("operator"))
  end

  test "a server without the option takes no deployments", c do
    options = Service.options!(c.environment)
    id = "off-#{System.unique_integer([:positive])}"
    start_supervised!({Loom, Keyword.merge(options[:instance], storage: :ets, id: id)})
    http = Keyword.delete(options[:server], :deployments)
    server = start_supervised!({Loom.Server, [instance: @instance] ++ http})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    client = %{url: "http://127.0.0.1:#{port}", token: token("operator")}

    assert {:error, %{status: 404}} = Loom.Client.Deployments.list(client)
    body = %{"workflows" => [definition("x")]}
    assert {:error, %{status: 404}} = Loom.Client.Deployments.deploy(client, body)
    assert {:ok, %{"deployment_methods" => []}} = Loom.Client.capabilities(client)
  end
end
