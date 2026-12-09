# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Pools do
  @moduledoc "Durable remote capacity pools. Configuration requires instance operator authority."
  for action <- [:get, :configure] do
    def unquote(action)(instance, context, command),
      do: :loom_pool.request(instance, unquote(action), context, command)
  end
end
