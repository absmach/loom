defmodule Loom.Server do
  @moduledoc """
  HTTP boundary for an independently supervised Loom instance.

  Supply `:instance`, immutable `:workflows` keyed by `{name, version}`, and an
  `:authenticate` function. The function receives a bearer token and returns
  `{:ok, %{context: trusted_context, workflows: [{name, version}]}}` or `:error`.
  It must resolve current authority; tokens and request fields are never contexts.
  Native instance authorization remains mandatory for every operation.

  Listener options use Bandit's format. Loopback is the default; use TLS or an
  authenticated private ingress before exposing bearer credentials to a network.
  This package owns no storage, migrations or worker lifecycle.
  """

  def child_spec(options) do
    {http, options} = Keyword.pop(options, :http, [])
    config = Loom.Server.Router.init(options)

    Bandit.child_spec(
      Keyword.merge([ip: {127, 0, 0, 1}, port: 4100], http)
      |> Keyword.put(:plug, {Loom.Server.Router, config})
    )
  end
end
