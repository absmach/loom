# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# Disposable qualification support only; never loaded by the running host.
defmodule RemoteHost.TestDatabase do
  @databases ~w(loom_pg4_remote_sender_test loom_pg4_remote_receiver_test loom_pg4_remote_sender loom_pg4_remote_receiver)

  def config(database, role \\ :runtime) when database in @databases do
    "1" = System.fetch_env!("LOOM_PG_REMOTE_TEST")

    {user, variable} =
      if role == :admin,
        do: {"loom_migrator", "LOOM_PG_TEST_MIGRATOR_PASSWORD"},
        else: {"loom_runtime", "LOOM_PG_TEST_RUNTIME_PASSWORD"}

    %{
      host: "127.0.0.1",
      port: String.to_integer(System.fetch_env!("LOOM_PG_TEST_PORT")),
      database: database,
      username: user,
      password: System.fetch_env!(variable),
      tls: :local,
      pool_size: 6,
      statement_timeout_ms: 3000,
      lock_timeout_ms: 2000,
      transaction_timeout_ms: 15000
    }
  end

  def prepare do
    for database <- @databases do
      admin = config(database, :admin)
      {:ok, %{schema_version: 21}} = Loom.Postgres.migrate(admin)
      :ok = Loom.Postgres.grant_runtime(admin, "loom_runtime")

      if database =~ "receiver" do
        {:ok, connection} = :loom_pg_connection.open(admin)

        try do
          sql = File.read!(Path.expand("../priv/postgres/0001_documents.sql", __DIR__))
          results = :epgsql.squery(connection, sql)
          true = Enum.all?(results, &match?({:ok, _, _}, &1))
        after
          :epgsql.close(connection)
        end
      end
    end
  end

  def reset_tests do
    # These fixed databases exist only in the disposable runner. Never reset the
    # recovery databases: they must survive all seven qualification VMs.
    for database <- ~w(loom_pg4_remote_sender_test loom_pg4_remote_receiver_test) do
      {:ok, connection} = :loom_pg_connection.open(config(database, :admin))

      try do
        {:ok, _, _} =
          :loom_pg_connection.query(
            connection,
            "TRUNCATE loom.instances, loom.effect_namespaces, loom.outbox_namespaces CASCADE",
            []
          )

        if database =~ "receiver" do
          {:ok, _, _} =
            :loom_pg_connection.query(connection, "TRUNCATE public.remote_host_documents", [])
        end
      after
        :epgsql.close(connection)
      end
    end
  end
end
