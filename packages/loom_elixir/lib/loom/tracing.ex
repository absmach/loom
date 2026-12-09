# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Tracing do
  @moduledoc "Optional tracing. The host supplies OpenTelemetry SDK and exporter configuration."
  def http(instance, parent, fun) do
    enabled = :loom_instance.options(instance) |> Map.get(:tracing, false)
    :loom_trace.span(enabled, parent, "loom.http", :parent, fun)
  end
end
