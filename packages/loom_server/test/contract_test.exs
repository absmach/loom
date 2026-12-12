# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server.ContractTest do
  use ExUnit.Case, async: true

  test "published routes plus subscription consumers cover the complete independent facade" do
    spec =
      :loom_server
      |> :code.priv_dir()
      |> Path.join("openapi.json")
      |> File.read!()
      |> Jason.decode!()

    operations =
      for {_, path} <- spec["paths"],
          {_, operation} <- path,
          operation["x-client-module"] not in [
            "Loom.Client.Worker",
            "Loom.Client.Leases",
            "Loom.Client.Pools",
            "Loom.Client.Deployments",
            "Loom.Client.Lifecycle",
            "Loom.Client.Service",
            "Loom.Client.Dev",
            # Inbound webhooks are called by third-party providers, not Loom clients.
            "external"
          ],
          do: operation["operationId"]

    worker_operations =
      for {_, path} <- spec["paths"],
          {_, operation} <- path,
          operation["x-client-module"] == "Loom.Client.Worker",
          do: operation["operationId"]

    worker_client =
      for {function, _} <- Loom.Client.Worker.__info__(:functions),
          do: "worker_" <> to_string(function)

    assert Enum.sort(worker_operations) == Enum.sort(worker_client)
    assert length(worker_operations) == 22

    lease_operations =
      for {_, path} <- spec["paths"],
          {_, operation} <- path,
          operation["x-client-module"] == "Loom.Client.Leases",
          do: operation["operationId"]

    lease_client =
      for {function, _} <- Loom.Client.Leases.__info__(:functions),
          do: "lease_" <> to_string(function)

    assert Enum.sort(lease_operations) == Enum.sort(lease_client)

    pool_operations =
      for {_, path} <- spec["paths"],
          {_, op} <- path,
          op["x-client-module"] == "Loom.Client.Pools",
          do: op["operationId"]

    pool_client =
      for {f, _} <- Loom.Client.Pools.__info__(:functions), do: "pool_" <> to_string(f)

    assert Enum.sort(pool_operations) == Enum.sort(pool_client)

    deployment_operations =
      for {_, path} <- spec["paths"],
          {_, op} <- path,
          op["x-client-module"] == "Loom.Client.Deployments",
          do: op["operationId"]

    assert Enum.sort(deployment_operations) ==
             Enum.sort(
               for {f, _} <- Loom.Client.Deployments.__info__(:functions),
                   do: "deployment_" <> to_string(f)
             )

    lifecycle_operations =
      for {_, path} <- spec["paths"],
          {_, op} <- path,
          op["x-client-module"] == "Loom.Client.Lifecycle",
          do: op["operationId"]

    lifecycle_client =
      for {f, _} <- Loom.Client.Lifecycle.__info__(:functions), do: "lifecycle_" <> to_string(f)

    assert Enum.sort(lifecycle_operations) == Enum.sort(lifecycle_client)
    assert length(lifecycle_operations) == 28

    dev_operations =
      for {_, path} <- spec["paths"],
          {_, op} <- path,
          op["x-client-module"] == "Loom.Client.Dev",
          do: op["operationId"]

    assert Enum.sort(dev_operations) ==
             Enum.sort(
               Enum.uniq(
                 for {f, _} <- Loom.Client.Dev.__info__(:functions), do: "dev_" <> to_string(f)
               )
             )

    service_operations =
      for {_, path} <- spec["paths"],
          {_, op} <- path,
          op["x-client-module"] == "Loom.Client.Service",
          do: op["operationId"]

    assert Enum.sort(service_operations) ==
             Enum.sort(
               for {f, _} <- Loom.Client.Service.__info__(:functions),
                   do: "service_" <> to_string(f)
             )

    consumers = Map.keys(spec["x-client-consumers"])

    facade =
      Loom.__info__(:functions)
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq()
      |> Enum.reject(&(&1 in [:start_link, :child_spec]))
      |> Enum.map(&to_string/1)

    client =
      Loom.Client.__info__(:functions)
      |> Enum.map(&elem(&1, 0))
      |> Enum.uniq()
      |> Enum.map(&to_string/1)

    assert Enum.sort(operations ++ consumers) == Enum.sort(client)

    assert Enum.sort(
             facade ++
               [
                 "capabilities",
                 "authoring_schema",
                 "authoring_catalogue",
                 "validate_definition",
                 "create_read_token"
               ]
           ) == Enum.sort(client)

    assert length(operations) == length(Enum.uniq(operations))
    assert spec["openapi"] == "3.1.0"
    assert spec["security"] == [%{"bearerAuth" => []}]

    for {path, methods} <- spec["paths"], {method, operation} <- methods do
      assert String.starts_with?(path, "/v1/") or path in ["/health/live", "/health/ready"]
      assert method in ["get", "post"]

      if method == "post" and operation["x-client-module"] != "external" do
        schema = operation["requestBody"]["content"]["application/json"]["schema"]
        refute schema["additionalProperties"]

        # publish_event is keyed by its event_id, which deduplicates the runs it starts;
        # send_request is keyed by its request_id, which returns the same response;
        # send_message is keyed by its message_id, which returns the same sequence;
        # update_metadata only sets and deletes keys, so a repeated request is harmless;
        # put_memory/delete_memory repeat harmlessly or answer stale_revision (expected_revision);
        # score_run is keyed by its score_id, which returns the same score;
        # submit_many carries a command_id in every item;
        # bulk_preview is a read whose selection is too large for a query string;
        # replay_check is a read whose journal request is too large for a query string;
        # a deployment is keyed by its content: the same one again changes nothing;
        # dev time controls move a local virtual clock and deduplicate nothing.
        unless operation["x-client-module"] in [
                 "Loom.Client.Worker",
                 "Loom.Client.Lifecycle",
                 "Loom.Client.Deployments",
                 "Loom.Client.Dev"
               ] or
                 operation["operationId"] in [
                   "lease_get",
                   "pool_get",
                   "validate_definition",
                   "publish_event",
                   "send_request",
                   "send_message",
                   "message_with_start",
                   "query",
                   "update_metadata",
                   "clear_step_cache",
                   "put_memory",
                   "score_run",
                   "delete_memory",
                   "create_read_token",
                   "complete_waitpoint",
                   "submit_many",
                   "bulk_preview",
                   "replay_check"
                 ],
               do: assert("command_id" in schema["required"])

        refute Map.has_key?(schema["properties"], "scope")
        refute Map.has_key?(schema["properties"], "context")
      end
    end
  end

  test "schema conversion never accepts native context or unbounded evidence lists" do
    body = %{
      "command_id" => "x",
      "expected_revision" => 0,
      "reason" => "test",
      "measurements" => %{"status" => "unknown", "counters" => []}
    }

    assert {:ok, %{measurements: %{schema_version: 1, status: :unknown, counters: []}}} =
             Loom.Server.Command.decode(body, :report_attempt)

    assert {:error, _} =
             Loom.Server.Command.decode(
               put_in(body, ["measurements", "schema_version"], 1),
               :report_attempt
             )

    assert {:error, _} =
             Loom.Server.Command.decode(
               put_in(
                 body,
                 ["measurements", "counters"],
                 List.duplicate(%{"name" => "tokens", "unit" => "tokens", "value" => 0}, 17)
               ),
               :report_attempt
             )

    assert {:error, _} =
             Loom.Server.Command.decode(Map.put(body, "roles", ["reporter"]), :report_attempt)
  end
end
