# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule DashboardHost.ServiceTest do
  use ExUnit.Case, async: false
  alias DashboardHost.Service

  setup do
    previous = Application.get_env(:dashboard_host, :service)
    directory = Path.join(System.tmp_dir!(), "loom-service-#{System.unique_integer([:positive])}")
    File.mkdir_p!(directory)
    app_file = Path.join(directory, "app")
    worker_file = Path.join(directory, "worker")
    File.write!(app_file, String.duplicate("a", 64))
    File.write!(worker_file, String.duplicate("w", 64))
    File.chmod!(app_file, 0o600)
    File.chmod!(worker_file, 0o600)

    Application.put_env(:dashboard_host, :service,
      app_token_file: app_file,
      worker_token_file: worker_file,
      http: [port: 0]
    )

    on_exit(fn ->
      if previous,
        do: Application.put_env(:dashboard_host, :service, previous),
        else: Application.delete_env(:dashboard_host, :service)

      File.rm_rf!(directory)
    end)

    %{app_file: app_file, worker_file: worker_file}
  end

  test "application and worker credentials have separate roles and revocation is immediate", c do
    assert {:ok, %{roles: [:application], context: app}} =
             Service.authenticate(String.duplicate("a", 64))

    assert app == DashboardHost.Demo.context()

    assert {:ok, %{roles: [:worker], context: worker}} =
             Service.authenticate(String.duplicate("w", 64))

    assert worker == Service.worker_context()
    assert :error = Service.authenticate("unknown")
    File.write!(c.worker_file, String.duplicate("r", 64))
    assert :error = Service.authenticate(String.duplicate("w", 64))
    assert {:ok, %{roles: [:worker]}} = Service.authenticate(String.duplicate("r", 64))
  end

  test "shared, unreadable and overly permissive token files fail closed", c do
    File.write!(c.worker_file, String.duplicate("a", 64))
    assert :error = Service.authenticate(String.duplicate("a", 64))
    File.write!(c.worker_file, String.duplicate("w", 64))
    File.chmod!(c.app_file, 0o644)
    assert :error = Service.authenticate(String.duplicate("w", 64))
    File.rm!(c.app_file)
    assert :error = Service.authenticate(String.duplicate("w", 64))
  end

  test "worker identity cannot submit, approve or administer, or cross scopes" do
    context = Service.worker_context()

    assert :allow =
             DashboardHost.Policy.authorize(
               :worker_claim,
               context,
               %{operation: "sample.draft"},
               %{}
             )

    for action <- [:submit, :gate_decision, :manage_capacity, :read] do
      assert :deny = DashboardHost.Policy.authorize(action, context, %{}, %{})
    end

    assert :deny =
             DashboardHost.Policy.authorize(
               :worker_claim,
               context,
               %{operation: "fixture.draft"},
               %{}
             )

    other = put_in(context.scope.tenant, "other")
    assert :deny = DashboardHost.Policy.authorize(:worker_discover, other, %{}, %{})
  end

  test "registered workflows validate and the service is opt-in" do
    for {_, definition} <- Service.workflows(),
        do: assert({:ok, _} = Loom.Workflow.validate(definition))

    assert map_size(Service.operations()) == 8
    Application.delete_env(:dashboard_host, :service)
    assert Service.children() == []
    assert Service.operations() == %{}
    assert :deny = Service.authorize_worker(:worker_discover, Service.worker_context(), %{})
  end

  test "trusted authoring directory loads bounded definitions and rejects version conflicts" do
    directory =
      Path.join(System.tmp_dir!(), "loom-registration-#{System.unique_integer([:positive])}")

    File.mkdir_p!(directory)
    previous = System.get_env("LOOM_AUTHORING_DIRECTORY")
    System.put_env("LOOM_AUTHORING_DIRECTORY", directory)

    on_exit(fn ->
      if previous,
        do: System.put_env("LOOM_AUTHORING_DIRECTORY", previous),
        else: System.delete_env("LOOM_AUTHORING_DIRECTORY")

      File.rm_rf!(directory)
    end)

    definition = Loom.Testing.fixture()

    definition = %{
      definition
      | name: "authored",
        steps: [%{hd(definition.steps) | operation: "authoring.extract", input: %{}}]
    }

    {:ok, bytes} = Loom.Authoring.encode(definition)
    File.write!(Path.join(directory, "one.json"), bytes)
    assert Service.development_workflows()[{"authored", "1"}] == definition
    File.write!(Path.join(directory, "duplicate.json"), bytes)
    assert_raise MatchError, fn -> Service.development_workflows() end
    File.rm!(Path.join(directory, "duplicate.json"))
    File.write!(Path.join(directory, "one.json"), "{}")
    assert_raise MatchError, fn -> Service.development_workflows() end
  end

  test "authoring repair evidence matches the deterministic operation and rejects tampering" do
    envelope = %{
      operation: "authoring.verify",
      operation_id: "owned-fixture",
      loop: %{phase: :verify, iteration: 1},
      input: %{
        "step" => %{"contains" => ":world"},
        "dependencies" => %{"candidate" => %{"source" => "def hello, do: :world"}}
      }
    }

    wire = envelope |> :json.encode() |> IO.iodata_to_binary() |> Jason.decode!()
    result = AuthoringWorker.Operation.result(wire)
    assert Service.authoring_result_valid?(envelope, result)

    refute Service.authoring_result_valid?(
             envelope,
             put_in(result, ["progress", "decision"], "repair")
           )

    refute Service.authoring_result_valid?(envelope, Map.put(result, "receipt_ref", "forged"))
  end
end
