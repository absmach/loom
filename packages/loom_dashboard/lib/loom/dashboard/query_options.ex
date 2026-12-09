# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.QueryOptions do
  @moduledoc false
  # Trusted host configuration, never derived from browser parameters.
  def read do
    options = Application.get_env(:loom_dashboard, :collection_options, [])
    allowed = [:page_size, :scan_limit, :attempt_scan_limit, :execution_scan_limit]

    unless Keyword.keyword?(options) and Enum.all?(Keyword.keys(options), &(&1 in allowed)),
      do: raise(ArgumentError, "invalid dashboard collection_options")

    page_size = Keyword.get(options, :page_size, 20)
    unless page_size in 1..100, do: raise(ArgumentError, "page_size must be 1..100")
    limits = Keyword.delete(options, :page_size)

    unless Enum.all?(limits, fn {_, value} -> is_integer(value) and value in 1..200_000 end),
      do: raise(ArgumentError, "collection limits must be 1..200_000")

    %{page_size: page_size, limits: limits}
  end
end
