defmodule Loom.Code.CrashRecoveryTest do
  use ExUnit.Case, async: false
  @tag timeout: 30_000
  test "flushed mutation intent survives SIGKILL without rerunning the effect" do
    directory = Path.join(System.tmp_dir!(), "loom-crash-#{System.system_time(:nanosecond)}")
    File.mkdir_p!(directory)
    script = Path.join(directory, "child.exs")

    File.write!(script, ~S'''
    defmodule CrashPolicy do
      def authorize(_, _, _, _), do: :allow
    end
    defmodule CrashOperation do
      def execute(envelope, %{directory: directory}) do
        File.write!(Path.join(directory, "effects"), "effect\n", [:append])
        IO.puts("EFFECT_STARTED")
        receive do :never -> :ok end
        Loom.Operation.result(envelope, :completed, %{}, receipt_ref: "receipt")
      end
    end
    [directory, mode] = System.argv()
    {:ok, _} = Application.ensure_all_started(:loom_elixir)
    storage = if System.get_env("LOOM_PG_CODE_TEST") == "1" do
      config = %{host: "127.0.0.1", port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
        database: "loom_pg6_code_crash", username: "loom_runtime",
        password: System.fetch_env!("LOOM_PG_TEST_RUNTIME_PASSWORD"), tls: :local}
      {:ok, pool} = Loom.Postgres.start_pool(:crash_pool, config)
      {:postgres, pool}
    else
      Application.put_env(:mnesia, :dir, String.to_charlist(Path.join(directory, "mnesia")))
      :mnesia
    end
    {:ok, instance} = Loom.start_link(id: "abrupt-crash", storage: storage,
      authorization: %{module: CrashPolicy, options: %{}},
      operations: %{{"effect", "1"} => %{module: CrashOperation, options: %{directory: directory}, effect: :uncertain_mutation}})
    if System.get_env("LOOM_PG_CODE_TEST") == "1" do
      false = :mnesia.system_info(:is_running) == :yes
      %{store: {:loom_store_pg, _}} = :loom_instance.dependencies(instance)
    end
    context = %{schema_version: 1, scope: %{application: "test", tenant: "t", resource: "r"}, actor: %{id: "host", authority_ref: "grant"}}
    definition = Loom.Workflow.new("crash", definition_version: "1", policy_version: "1", limits: %{
      max_steps: 1, max_attempts: 1, max_duration_ms: 60_000, max_output_bytes: 1024, max_cost_microunits: 0})
      |> Loom.Workflow.operation("effect", "effect", "1")
    submission = Loom.Workflow.submission(definition, "command", "run", %{})
    {:ok, %{workflow_id: id}} = Loom.submit(instance, context, submission)
    if mode == "start" do
      File.write!(Path.join(directory, "workflow"), id)
      Process.sleep(:infinity)
    else
      ^id = File.read!(Path.join(directory, "workflow"))
      {:ok, %{status: :suspended, steps: [%{status: :uncertain}]}} = Loom.Testing.await_status(instance, context, id, :suspended)
      "effect\n" = File.read!(Path.join(directory, "effects"))
      IO.puts("RECOVERY_OK")
    end
    ''')

    paths = :code.get_path() |> Enum.map(&List.to_string/1) |> Enum.filter(&File.dir?/1)
    args = ["--erl", "+S 2:2"] ++ Enum.flat_map(paths, &["-pa", &1]) ++ [script, directory]
    executable = System.find_executable("elixir")

    port =
      Port.open({:spawn_executable, String.to_charlist(executable)}, [
        :binary,
        :exit_status,
        :stderr_to_stdout,
        {:args, Enum.map(args ++ ["start"], &String.to_charlist/1)}
      ])

    try do
      await_output(port, "EFFECT_STARTED", "")
      wait_file(Path.join(directory, "workflow"))
      {:os_pid, pid} = Port.info(port, :os_pid)
      {_, 0} = System.cmd("kill", ["-KILL", Integer.to_string(pid)])
      assert_receive {^port, {:exit_status, _}}, 5000
      {output, status} = System.cmd(executable, args ++ ["recover"], stderr_to_stdout: true)
      assert status == 0, output
      assert output =~ "RECOVERY_OK"
      assert File.read!(Path.join(directory, "effects")) == "effect\n"
    after
      if Port.info(port) do
        {:os_pid, pid} = Port.info(port, :os_pid)
        System.cmd("kill", ["-KILL", Integer.to_string(pid)], stderr_to_stdout: true)
        Port.close(port)
      end

      File.rm_rf!(directory)
    end
  end

  defp await_output(port, expected, output) do
    receive do
      {^port, {:data, data}} ->
        output = output <> data
        unless String.contains?(output, expected), do: await_output(port, expected, output)

      {^port, {:exit_status, status}} ->
        flunk("child failed #{status}: #{output}")
    after
      10_000 -> flunk("child timed out: #{output}")
    end
  end

  defp wait_file(path, attempts \\ 100)
  defp wait_file(_, 0), do: flunk("submission was not acknowledged")

  defp wait_file(path, attempts) do
    unless File.exists?(path) do
      Process.sleep(10)
      wait_file(path, attempts - 1)
    end
  end
end
