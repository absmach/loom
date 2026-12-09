# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.QueryOptionsTest do
  use ExUnit.Case, async: false
  alias Loom.Dashboard.QueryOptions

  setup do
    original = Application.get_env(:loom_dashboard, :collection_options)
    Application.delete_env(:loom_dashboard, :collection_options)

    on_exit(fn ->
      if original,
        do: Application.put_env(:loom_dashboard, :collection_options, original),
        else: Application.delete_env(:loom_dashboard, :collection_options)
    end)
  end

  test "defaults stay small and larger cohorts require explicit host configuration" do
    assert QueryOptions.read() == %{page_size: 20, limits: []}

    options = [
      page_size: 50,
      scan_limit: 200_000,
      attempt_scan_limit: 200_000,
      execution_scan_limit: 200_000
    ]

    Application.put_env(:loom_dashboard, :collection_options, options)
    assert QueryOptions.read() == %{page_size: 50, limits: Keyword.delete(options, :page_size)}
  end

  test "rejects unknown, oversized and malformed bounds" do
    for options <- [
          [page_size: 101],
          [scan_limit: 200_001],
          [scan_limit: 0],
          [attempt_scan_limit: "200000"],
          [execution_scan_limit: 200_001],
          [unknown: 1]
        ] do
      Application.put_env(:loom_dashboard, :collection_options, options)
      assert_raise ArgumentError, &QueryOptions.read/0
    end
  end
end
