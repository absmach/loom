# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Airlock.GatewayHost do
  @moduledoc """
  Airlock host and fenced attempt authorizer for a named Loom gateway bridge.

      defmodule MyApp.ModelGateway do
        use Loom.Airlock.GatewayHost, server: MyApp.LoomGateway
      end

  Configure this module as both Airlock.ModelGateway `:host` and `:durable_host`,
  and Airlock.GatewayToken `:attempt_authorizer` with `require_fence: true`.
  The gateway policy's `binding(attempt_id)` returns the immutable worker claim
  identity and a current worker client; credentials never come from the guest.
  A missing durable-host configuration refuses calls before provider forwarding.
  """
  defmacro __using__(opts) do
    server = Keyword.fetch!(opts, :server)

    quote do
      @behaviour Airlock.ModelGateway.Host
      @behaviour Airlock.ModelGateway.DurableHost
      @behaviour Airlock.AttemptAuthorizer
      def attempt_status(id), do: Loom.Airlock.Gateway.attempt_status(unquote(server), id)
      def attribution_for_attempt(id), do: %{attempt_id: id}
      def prepare_call(call), do: Loom.Airlock.Gateway.prepare_call(unquote(server), call)
      def capture_call(report), do: Loom.Airlock.Gateway.capture_call(unquote(server), report)

      def reserve(_),
        do: {:error, %{status: 503, message: "durable gateway accounting is required"}}

      def record_model_call(_), do: {:error, :durable_gateway_required}
    end
  end
end
