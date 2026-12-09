# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

# The application itself starts the durable server from the environment, so the tests
# start only what it depends on (the `test` alias in mix.exs).
Application.put_env(:loom_core, :strict_actions, true)

for app <- [:loom_server, :loom_dashboard, :phoenix_live_view, :bandit],
    do: {:ok, _} = Application.ensure_all_started(app)

ExUnit.start()
