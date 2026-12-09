# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Server do
  @moduledoc """
  HTTP boundary for an independently supervised Loom instance.

  Supply `:instance`, the host's `:workflows` keyed by `{name, version}`, and an
  `:authenticate` function. The function receives a bearer token and returns
  `{:ok, %{context: trusted_context, workflows: [{name, version}]}}` or `:error`;
  `workflows: :all` is every version, also those deployed to the instance later
  (`Loom.Deployments`).
  It must resolve current authority; tokens and request fields are never contexts.
  Native instance authorization remains mandatory for every operation.

  Listener options use Bandit's format. Loopback is the default; use TLS or an
  authenticated private ingress before exposing bearer credentials to a network.
  This listener owns no storage or migrations. Use `Loom.Server.Host` to supervise
  a PostgreSQL runtime, instance and listener together; worker lifecycle lives in the engine.

  `deployments: true` lets operators deploy workflows over the API; see
  `Loom.Server.Deployments`.

  `:browser` is a function of a `Plug.Conn` that answers every request outside `/v1`
  and `/health`, so one listener can serve the API and a web interface.

  `:push` endpoints let Loom invoke HTTPS functions for remote operations; see
  `Loom.Server.Push`. `:webhooks` sources accept signed third-party webhooks as
  events; see `Loom.Server.Webhooks`.
  """

  def child_spec(options) do
    {http, options} = Keyword.pop(options, :http, [])
    {callback_url, options} = Keyword.pop(options, :callback_url)
    endpoints = Loom.Server.Push.endpoints!(Keyword.get(options, :push, []))
    webhooks = Loom.Server.Webhooks.sources!(Keyword.get(options, :webhooks, []))

    config =
      Loom.Server.Router.init(
        options
        |> Keyword.put(:push, endpoints)
        |> Keyword.put(:webhooks, webhooks)
      )

    listener =
      Bandit.child_spec(
        Keyword.merge([ip: {127, 0, 0, 1}, port: 4100], http)
        |> Keyword.put(:plug, {Loom.Server.Router, config})
      )

    # With push endpoints, one supervisor runs the listener and a dispatcher per endpoint.
    case endpoints do
      [] ->
        listener

      _ ->
        %{
          id: listener.id,
          type: :supervisor,
          start: {Loom.Server.Push, :start_link, [listener, config, endpoints, callback_url]}
        }
    end
  end

  @doc "The HTTP listener of a started `Loom.Server`, for `ThousandIsland.listener_info/1`."
  defdelegate listener(server), to: Loom.Server.Push
end
