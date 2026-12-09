# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

import Config
config :embedded_host, storage: if(config_env() == :test, do: :ets, else: :postgres)
