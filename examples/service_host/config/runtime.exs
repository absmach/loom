# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

import Config

config :service_host,
  ha: System.get_env("LOOM_HA", "false") == "true",
  remote_recovery:
    (case System.get_env("LOOM_REMOTE_RECOVERY", "explicit") do
       "explicit" -> :explicit
       "reattach" -> :reattach
       _ -> raise "invalid LOOM_REMOTE_RECOVERY"
     end),
  instance_id: System.fetch_env!("LOOM_INSTANCE_ID"),
  http_port: String.to_integer(System.fetch_env!("LOOM_HTTP_PORT")),
  postgres: %{
    host: System.fetch_env!("LOOM_PG_HOST"),
    port: String.to_integer(System.get_env("LOOM_PG_PORT", "5432")),
    database: System.fetch_env!("LOOM_PG_DATABASE"),
    username: System.fetch_env!("LOOM_PG_USERNAME"),
    tls:
      case System.get_env("LOOM_PG_TLS", "verify") do
        "verify" -> :verify
        "local" -> :local
        "off" -> :off
        _ -> raise "LOOM_PG_TLS must be verify, local or off"
      end
  }
