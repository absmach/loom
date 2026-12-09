# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

import Config

# Requests and page events are not logged: they carry tokens, sessions and run data.
config :phoenix, :logger, false
config :phoenix, :json_library, Jason
config :logger, level: if(config_env() == :test, do: :debug, else: :info)
