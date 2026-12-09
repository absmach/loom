# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Leases do
  @moduledoc """
  Resource fencing handshake. Prepare returns a pending fence. The product store
  must transactionally revoke the old grant and install the new fence/holder/deadline
  before its receipt can authorize activation. Every business mutation checks that
  same active fence in its own transaction. A Loom read is never a mutation fence.
  """
  for action <- [:get, :prepare, :activate, :release] do
    def unquote(action)(instance, context, command),
      do: :loom_resource_lease.request(instance, unquote(action), context, command)
  end
end
