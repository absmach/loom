# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Client.Leases do
  @moduledoc "Resource-fence commands; product-side transactional enforcement and attested receipts are required."
  for action <- [:get, :prepare, :activate, :release] do
    def unquote(action)(client, command),
      do:
        Loom.Client.Transport.request(
          client,
          :post,
          "/v1/leases/" <> unquote(to_string(action)),
          command
        )
  end
end
