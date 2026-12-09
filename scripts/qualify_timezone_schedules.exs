# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Cold-VM schedule recovery against the runner's owned PostgreSQL database.
Code.require_file("pg6_database.exs", __DIR__)

defmodule TimezoneQualification do
  def authorize(_, _, _, _), do: :allow

  def run(mode) do
    {:ok, _} = Application.ensure_all_started(:loom_elixir)

    if mode == "first" do
      {:ok, %{schema_version: 14}} = :loom_pg_migrations.migrate(PG6.Database.config(:admin), 14)
      {:error, :incompatible_schema} = :loom_pg_migrations.check(PG6.Database.config(:admin))
      PG6.Database.migrate()
    end

    {:ok, pool} = Loom.Postgres.start_pool(:timezone_pool, PG6.Database.config())

    {:ok, instance} =
      Loom.start_link(
        id: "timezone-cold-vm",
        storage: {:postgres, pool},
        authorization: %{module: __MODULE__, options: %{}},
        operations: %{}
      )

    context = %{
      schema_version: 1,
      scope: %{application: "tz", tenant: "fixture", resource: "workspace"},
      actor: %{id: "owner", authority_ref: "fixture"}
    }

    a = DateTime.to_unix(~U[2099-10-25 00:30:00Z], :millisecond)
    b = a + 3_600_000

    definition = %{
      Loom.Testing.fixture()
      | steps: [%{id: "review", kind: :gate, dependencies: [], policy: "review"}]
    }

    if mode == "first" do
      for id <- ["allow", "forbid", "catchup", "skip"] do
        c =
          Loom.Schedule.cron(definition, id, "create-" <> id, %{}, "30 2 * * *",
            timezone: "Europe/Paris",
            start_at_unix_ms: a,
            misfire: if(id == "skip", do: :skip, else: :coalesce),
            misfire_grace_ms: 0,
            enabled: id in ["allow", "forbid"],
            overlap: if(id == "forbid", do: :forbid, else: :allow),
            reason: "Timezone recovery fixture"
          )

        {:ok, _} = Loom.create_schedule(instance, context, c)
      end
    else
      for id <- ["catchup", "skip"] do
        {:ok, snapshot} = Loom.schedule(instance, context, id)

        {:ok, _} =
          Loom.set_schedule(
            instance,
            context,
            Loom.Schedule.change(snapshot, "resume-" <> id, true, "Catch up after outage")
          )
      end
    end

    owner = :loom_instance.service(instance, :loom_instance_recovery)
    :ok = GenServer.call(owner, :ready)
    {registry, options} = :sys.get_state(owner)
    :ok = :sys.suspend(owner)

    try do
      now = if mode == "first", do: a, else: b + 1
      :ok = :loom_schedule.run_due(registry, options, now)
      :ok = :loom_schedule.run_due(registry, options, now)

      for id <- ["allow", "forbid", "catchup", "skip"] do
        {:ok, snapshot} = Loom.schedule(instance, context, id)
        true = snapshot.timezone_database == :loom_timezone.version()
        {:ok, %{occurrences: occurrences}} = Loom.schedule_history(instance, context, id)

        if mode == "second" do
          case {id, occurrences} do
            {"allow",
             [
               %{status: :accepted, scheduled_for_unix_ms: ^a, workflow_id: wa},
               %{status: :accepted, scheduled_for_unix_ms: ^b, workflow_id: wb}
             ]} ->
              true = wa != wb

            {"forbid",
             [
               %{status: :accepted},
               %{status: :skipped, reason: :overlap, scheduled_for_unix_ms: ^b}
             ]} ->
              :ok

            {"catchup", [%{status: :accepted, missed_count: 1, scheduled_for_unix_ms: ^b}]} ->
              :ok

            {"skip", [%{status: :skipped, missed_count: 2, scheduled_for_unix_ms: ^b}]} ->
              :ok

            other ->
              raise "Unexpected history: #{inspect(other)}"
          end
        else
          true = length(occurrences) == if(id in ["allow", "forbid"], do: 1, else: 0)
        end
      end
    after
      :sys.resume(owner)
    end

    GenServer.stop(instance)
    :ok = Loom.Postgres.stop_pool(pool)
    IO.puts("PASS #{mode}: timezone cursor, immutable rules, occurrence identities and overlap")
  end
end

TimezoneQualification.run(hd(System.argv()))
