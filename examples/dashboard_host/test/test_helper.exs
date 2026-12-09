# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

Code.require_file("../scripts/database.exs", __DIR__)

ExUnit.start(
  exclude:
    if(Application.get_env(:dashboard_host, :budget_microunits), do: [], else: [:budget]) ++
      if(Application.get_env(:dashboard_host, :event_history_limit), do: [], else: [:retention]) ++
      if(Application.fetch_env!(:dashboard_host, :storage) == :postgres,
        do: [],
        else: [:postgres]
      )
)

false = :mnesia in Enum.map(Application.started_applications(), &elem(&1, 0))
ExUnit.after_suite(fn _ -> Application.stop(:dashboard_host) end)
