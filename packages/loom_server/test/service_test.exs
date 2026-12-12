# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.ServiceTest do
  # The durable server's configuration, tokens and policy. In memory here;
  # scripts/check_durable_server.py runs the release on PostgreSQL and kills it.
  use ExUnit.Case, async: false
  alias Loom.Client.Worker, as: W
  alias Loom.Server.{LiveFolder, Service}

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    workflows = Path.join(dir, "workflows")
    File.mkdir_p!(workflows)

    File.write!(
      Path.join(workflows, "research.json"),
      Jason.encode!(%{
        "schema_version" => 1,
        "name" => "research",
        "definition_version" => "1",
        "policy_version" => "1",
        "limits" => %{
          "max_steps" => 1,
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
            "operation" => "agent.ask",
            "operation_version" => "1",
            "input" => %{}
          }
        ]
      })
    )

    File.write!(
      Path.join(workflows, "operations.json"),
      Jason.encode!(%{
        "agent.ask@1" => %{"effect" => "billable", "lease_ms" => 45_000},
        "rate_limits" => %{"tpm" => %{"limit" => 10, "period_ms" => 60_000}}
      })
    )

    environment =
      for kind <- ~w(app worker operator), into: %{} do
        file = Path.join(dir, kind <> ".token")
        File.write!(file, token(kind) <> "\n")
        {"LOOM_#{String.upcase(kind)}_TOKEN_FILE", file}
      end

    environment =
      Map.merge(environment, %{
        "LOOM_WORKFLOWS" => workflows,
        "LOOM_PG_HOST" => "127.0.0.1",
        "LOOM_PG_DATABASE" => "loom",
        "LOOM_PG_USERNAME" => "loom_runtime",
        "LOOM_PG_PASSWORD" => "secret",
        "LOOM_PG_TLS" => "local",
        "LOOM_HTTP_PORT" => "0"
      })

    %{environment: environment}
  end

  defp token(name), do: String.pad_trailing(name <> "-", 40, "x")

  # The service's own instance and listener, on in-memory storage.
  defp serve(environment) do
    options = Service.options!(environment)
    name = options[:instance][:name]
    id = "service-#{System.unique_integer([:positive])}"
    start_supervised!({Loom, Keyword.merge(options[:instance], storage: :ets, id: id)})
    start_supervised!({LiveFolder, [instance: name, interval_ms: 20] ++ options[:folder]})
    server = start_supervised!({Loom.Server, [instance: name] ++ options[:server]})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    fn name -> %{url: "http://127.0.0.1:#{port}", token: token(name)} end
  end

  defp submit(client, id),
    do:
      Loom.Client.submit(client, %{
        "command_id" => id,
        "host_run_id" => id,
        "workflow" => "research",
        "version" => "1",
        "input" => %{}
      })

  @ask %{"operations" => [%{"operation" => "agent.ask", "version" => "1"}], "wait_ms" => 5000}

  test "a run goes through with separate tokens, recording its calls", c do
    as = serve(c.environment)
    assert {:ok, %{"workflow_id" => run}} = submit(as.("app"), "r1")
    assert {:ok, %{"attempts" => [attempt]}} = W.discover(as.("worker"), @ask)
    id = Map.take(attempt, ~w(workflow_id attempt_id)) |> Map.put("claim_id", "c")
    # The lease comes from operations.json.
    assert {:ok, %{"lease_ms" => 45_000}} = W.claim(as.("worker"), id)
    assert {:ok, _} = W.start(as.("worker"), id)
    limit = %{"key" => "tpm", "kind" => "rate_limit", "limiter" => "tpm", "units" => 1}
    assert {:ok, %{"state" => "completed"}} = W.journal_begin(as.("worker"), Map.merge(id, limit))
    call = %{"key" => "model", "effect" => "billable", "input" => %{}}
    assert {:ok, %{"state" => "new"}} = W.journal_begin(as.("worker"), Map.merge(id, call))
    commit = %{"key" => "model", "outcome" => "completed", "result" => "answer"}
    assert {:ok, _} = W.journal_commit(as.("worker"), Map.merge(id, commit))
    done = %{"outcome" => "completed", "output" => %{}, "receipt_ref" => "r"}
    assert {:ok, _} = W.complete(as.("worker"), Map.merge(id, done))

    assert Enum.find_value(1..200, fn _ ->
             {:ok, %{"status" => status}} = Loom.Client.get(as.("app"), run)
             status == "completed" || (Process.sleep(10) && nil)
           end)

    assert {:ok, %{"entries" => entries}} = Loom.Client.journal(as.("app"), run, "ask")
    assert %{"result" => "answer"} = Enum.find(entries, &(&1["key"] == "model"))
  end

  test "the server reports its deployed workflows with their runs", c do
    as =
      serve(
        Map.merge(c.environment, %{
          "LOOM_APPLICATION_NAME" => "Shop",
          "LOOM_ENVIRONMENT" => "test"
        })
      )

    {:ok, %{"workflow_id" => run}} = submit(as.("app"), "r1")
    assert {:ok, report} = Loom.Client.resources(as.("app"))
    assert %{"status" => "available"} = report
    assert [%{"application_name" => "Shop", "environment" => "test"}] = report["services"]

    assert [
             %{
               "name" => "research",
               "definition_version" => "1",
               "step_count" => 1,
               "operations" => [%{"name" => "agent.ask", "version" => "1"}],
               "runs" => [%{"workflow_id" => ^run}]
             }
           ] = report["workflows"]
  end

  test "each token keeps to its role", c do
    as = serve(c.environment)
    {:ok, %{"workflow_id" => run}} = submit(as.("app"), "r1")
    assert {:error, %{status: 401}} = submit(as.("nobody"), "r2")
    assert {:error, %{status: 403}} = submit(as.("worker"), "r2")
    assert {:error, %{status: 403}} = Loom.Client.get(as.("worker"), run)
    assert {:error, %{status: 403}} = W.discover(as.("app"), @ask)
    assert {:error, %{status: 403}} = W.discover(as.("operator"), @ask)

    change = %{
      "command_id" => "raise",
      "expected_revision" => 0,
      "limiter" => "tpm",
      "reason" => "more quota",
      "limit" => 20,
      "period_ms" => 60_000
    }

    assert {:error, %{status: 403}} = Loom.Client.set_rate_limit(as.("app"), change)
    assert {:ok, _} = Loom.Client.set_rate_limit(as.("operator"), change)
    assert {:ok, %{"status" => _}} = Loom.Client.get(as.("operator"), run)
    # No development controls on a real server.
    assert {:error, %{status: 404}} = Loom.Client.Dev.time(as.("operator"))
  end

  test "the policy holds on its own, without the HTTP role checks" do
    scope = %{application: "loom", tenant: "default", resource: "default"}

    ask = fn kind, action, scope ->
      context = %{schema_version: 1, scope: scope, actor: %{id: kind, authority_ref: kind}}

      Service.Policy.authorize(action, context, %{}, %{
        scope: %{application: "loom", tenant: "default", resource: "default"}
      })
    end

    for {action, allowed} <- [
          worker_claim: ["worker"],
          worker_journal: ["worker"],
          submit: ["app", "operator"],
          read: ["viewer", "app", "operator"],
          gate_decision: ["app", "operator"],
          execute: ["app", "operator"],
          manage_schedules: ["app", "operator"],
          manage_rate_limits: ["operator"],
          manage_deployments: ["operator", "folder"],
          lifecycle_admin: ["operator"]
        ],
        kind <- ["viewer", "app", "worker", "operator", "folder", "other"] do
      assert {action, kind, ask.(kind, action, scope)} ==
               {action, kind, if(kind in allowed, do: :allow, else: :deny)}

      assert ask.(kind, action, %{scope | tenant: "another"}) == :deny
    end
  end

  test "tokens are read again for every request, so they rotate without a restart", c do
    as = serve(c.environment)
    file = c.environment["LOOM_APP_TOKEN_FILE"]
    ok? = fn name -> match?({:ok, _}, Loom.Client.list(as.(name), %{})) end

    File.write!(file, token("next") <> "\r\n  " <> token("app") <> "\n\n")
    assert ok?.("app") and ok?.("next")
    File.write!(file, token("next"))
    assert ok?.("next") and not ok?.("app")

    # A file that is empty, malformed or gone admits nobody, and the others still work.
    for content <- ["", "short\n", token("next") <> "\nshort\n"] do
      File.write!(file, content)
      refute ok?.("next")
    end

    File.rm!(file)
    refute ok?.("next")
    assert ok?.("operator")
  end

  describe "users" do
    setup c do
      file = Path.join(c.tmp_dir, "users")

      write = fn lines -> File.write!(file, Enum.join(lines, "\n")) end

      write.([
        "# name role token",
        "",
        "vera viewer #{token("vera")}",
        "milo\tmember   #{token("milo")}\r",
        "ana@example.com operator #{token("ana")}"
      ])

      %{write: write, users: file, environment: Map.put(c.environment, "LOOM_USERS_FILE", file)}
    end

    test "act under their own name, within their role", c do
      as = serve(c.environment)
      assert {:ok, %{"workflow_id" => run}} = submit(as.("milo"), "r1")
      assert {:error, %{status: 403}} = submit(as.("vera"), "r2")

      assert {:ok, %{"workflow_id" => ^run, "revision" => revision}} =
               Loom.Client.get(as.("vera"), run)

      assert {:ok, _} = Loom.Client.list(as.("vera"), %{})

      cancel = %{
        "command_id" => "stop",
        "expected_revision" => revision,
        "reason" => "not needed"
      }

      assert {:error, %{status: 403}} = Loom.Client.cancel(as.("vera"), run, cancel)

      # The run moves on while its step is offered to workers.
      assert Enum.find_value(1..20, fn _ ->
               {:ok, %{"revision" => now}} = Loom.Client.get(as.("ana"), run)
               cancel = %{cancel | "expected_revision" => now}
               match?({:ok, _}, Loom.Client.cancel(as.("ana"), run, cancel))
             end)

      {:ok, %{"events" => events}} = Loom.Client.events(as.("vera"), run, %{})
      assert Enum.any?(events, &(&1["data"]["actor_id"] == "ana@example.com"))

      for name <- ~w(vera milo) do
        assert {:error, %{status: 403}} =
                 Loom.Client.Deployments.retire(as.(name), %{"workflows" => []})
      end

      # A user is never a worker.
      assert {:error, %{status: 403}} = W.discover(as.("ana"), @ask)
    end

    test "lose access with their line, and a wrong line only admits nobody", c do
      as = serve(c.environment)
      ok? = fn name -> match?({:ok, _}, Loom.Client.list(as.(name), %{})) end
      assert ok?.("vera") and ok?.("milo")

      c.write.(["vera viewer #{token("vera")}", "milo member", "ana admin #{token("ana")}"])
      assert ok?.("vera") and not ok?.("milo") and not ok?.("ana")
      File.rm!(c.users)
      refute ok?.("vera")
      assert ok?.("app")
    end

    test "stay signed in until the token is gone", c do
      alias Loom.Server.Users
      assert :error = Users.sign_in(c.users, token("nobody"))

      assert {:ok, %{name: "vera", role: "viewer"}, session} =
               Users.sign_in(c.users, token("vera"))

      refute session =~ token("vera")
      assert {:ok, %{name: "vera"}, id} = Users.session(c.users, session)
      assert {:ok, _, ^id} = Users.session(c.users, session)

      # Another token of the same user, and then the first one removed.
      c.write.(["vera viewer #{token("vera2")}", "vera viewer #{token("vera")}"])
      assert {:ok, _, ^id} = Users.session(c.users, session)
      c.write.(["vera viewer #{token("vera2")}", "milo member #{token("vera")}"])
      assert :error = Users.session(c.users, session)

      # A session cannot be made into someone else's.
      c.write.(["vera viewer #{token("vera")}", "ana operator #{token("ana")}"])
      [_, signed] = String.split(session, ".", parts: 2)
      forged = Base.url_encode64("ana", padding: false) <> "." <> signed

      for bad <- [forged, signed, "", ".", session <> "x", nil],
          do: assert(:error = Users.session(c.users, bad))
    end

    test "a mistake in the file is named at the start, without the token", c do
      refused = fn lines ->
        c.write.(lines)

        Exception.message(assert_raise(ArgumentError, fn -> Service.options!(c.environment) end))
      end

      good = "vera viewer #{token("vera")}"

      for {line, problem} <- [
            {"milo member", "line 2 must be a name, a role and a token"},
            {"milo admin #{token("m")}", "line 2 needs the role"},
            {"milo member short", "at least 32 characters"},
            {"app member #{token("m")}", "a name the server needs"},
            {"mi/lo member #{token("m")}", "needs a name of"},
            {"vera operator #{token("m")}", "a second role"},
            {"milo member #{token("vera")}", "repeats a token"},
            {"milo member #{token("app")}", "share a token"}
          ] do
        message = refused.([good, line])
        assert message =~ problem
        refute message =~ token("m")
      end

      File.rm!(c.users)

      assert_raise ArgumentError, ~r/LOOM_USERS_FILE: .* cannot be read/, fn ->
        Service.options!(c.environment)
      end
    end
  end

  test "a mistake in the environment is named", c do
    refused = fn changes ->
      Exception.message(
        assert_raise(ArgumentError, fn ->
          Service.options!(Map.reject(Map.merge(c.environment, changes), &is_nil(elem(&1, 1))))
        end)
      )
    end

    for variable <-
          ~w(LOOM_WORKFLOWS LOOM_APP_TOKEN_FILE LOOM_WORKER_TOKEN_FILE LOOM_PG_HOST LOOM_PG_DATABASE LOOM_PG_USERNAME),
        missing <- [nil, ""],
        do: assert(refused.(%{variable => missing}) =~ variable <> " is not set")

    assert refused.(%{"LOOM_PG_PASSWORD" => nil}) =~ "LOOM_PG_PASSWORD_FILE is not set"
    assert refused.(%{"LOOM_PG_PASSWORD" => ""}) =~ "LOOM_PG_PASSWORD is empty"
    assert refused.(%{"LOOM_PG_PORT" => "x"}) =~ "LOOM_PG_PORT must be 1 to 65535"
    assert refused.(%{"LOOM_PG_POOL_SIZE" => "65"}) =~ "LOOM_PG_POOL_SIZE must be 1 to 64"
    assert refused.(%{"LOOM_HTTP_IP" => "all"}) =~ "LOOM_HTTP_IP must be an IP address"
    assert refused.(%{"LOOM_PG_TLS" => "plain"}) =~ "LOOM_PG_TLS must be verify, local or off"
    assert refused.(%{"LOOM_RETENTION_DAYS" => "0"}) =~ "LOOM_RETENTION_DAYS must be 1 to 3650"

    assert refused.(%{"LOOM_RETENTION_DAYS" => "a week"}) =~
             "LOOM_RETENTION_DAYS must be 1 to 3650"

    retention = fn environment ->
      for {Loom.Server.Retention, options} <- Service.options!(environment)[:children],
          do: options[:days]
    end

    assert retention.(c.environment) == []
    assert retention.(Map.put(c.environment, "LOOM_RETENTION_DAYS", "30")) == [30]
    assert refused.(%{"LOOM_PG_HOST" => "db.example.com"}) =~ "LOOM_PG_TLS=local needs"

    assert refused.(%{"LOOM_PG_TLS" => "off", "LOOM_PG_HOST" => "8.8.8.8"}) =~
             "LOOM_PG_TLS=off a private"

    assert refused.(%{"LOOM_APP_TOKEN_FILE" => "/none"}) =~ "LOOM_APP_TOKEN_FILE: /none cannot be"

    File.write!(c.environment["LOOM_APP_TOKEN_FILE"], "short")
    assert refused.(%{}) =~ "tokens of at least 32 characters"
    File.write!(c.environment["LOOM_APP_TOKEN_FILE"], token("worker"))
    assert refused.(%{}) =~ "share a token"
  end

  test "every action the engine knows is granted to one kind of token, by name" do
    allowed = &Service.Policy.allowed?/2

    for action <- Loom.Authorization.actions() do
      kinds = for kind <- ~w(viewer app worker operator), allowed.(kind, action), do: kind

      assert kinds in [
               ["viewer", "app", "operator"],
               ["app", "operator"],
               ["worker"],
               ["operator"]
             ],
             "#{action}: #{inspect(kinds)}"
    end

    # A viewer changes nothing.
    for action <- Loom.Authorization.actions(), allowed.("viewer", action) do
      assert to_string(action) =~ ~r/\A(observe_|read|list|lease_read)/
    end

    for kind <- ~w(viewer app worker operator other),
        do: refute(allowed.(kind, :an_action_of_a_later_version))
  end
end
