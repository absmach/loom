# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Client.Pools do
  @moduledoc "Named remote capacity pools, using a scoped operator credential."
  for action <- [:get, :configure] do
    def unquote(action)(client, command),
      do:
        Loom.Client.Transport.request(
          client,
          :post,
          "/v1/pools/" <> unquote(to_string(action)),
          command
        )
  end
end
