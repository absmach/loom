# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule RemoteHost.Policy do
  @behaviour Loom.Authorization
  @impl true
  def authorize(action, context, resource, _) do
    cond do
      context != RemoteHost.context() ->
        :deny

      not RemoteHost.allowed?(:native, action) ->
        :deny

      action in [:submit_complete, :reconcile_complete, :cancel_effect_complete, :settle_usage] ->
        envelope = Map.delete(resource, :result)
        result = resource.result
        unknown = result == RemoteHost.Sender.unknown(envelope)

        if (action != :settle_usage and unknown) or RemoteHost.Sender.verified?(envelope, result),
          do: :allow,
          else: :deny

      true ->
        :allow
    end
  end
end
