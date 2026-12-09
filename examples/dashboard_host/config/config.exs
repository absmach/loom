# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

import Config

config :dashboard_host,
  storage: :postgres,
  seed: false

config :dashboard_host, DashboardHost.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  url: [host: "localhost"],
  render_errors: [formats: [html: DashboardHost.ErrorHTML], layout: false],
  check_origin: ["//localhost", "//127.0.0.1"],
  http: [ip: {127, 0, 0, 1}, port: 4105],
  secret_key_base: String.duplicate("loom-local-fixture-", 5),
  live_view: [signing_salt: "loom-demo"],
  pubsub_server: DashboardHost.PubSub,
  server: false

config :phoenix, :json_library, Jason
