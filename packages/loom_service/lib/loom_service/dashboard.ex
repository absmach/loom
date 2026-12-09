# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomService.Dashboard do
  @moduledoc """
  The dashboard of the durable server, on the same address as its API.

  People sign in with their token from the users file (`Loom.Server.Users`). It is off
  without `LOOM_USERS_FILE`: there is nobody to let in.

  `LOOM_PUBLIC_URL` is the address people open when a proxy with TLS stands in front,
  for example `https://loom.example.com`. Live updates are accepted from that address
  only, and cookies are then sent over HTTPS only.
  """
  alias LoomService.Dashboard.Endpoint

  @doc "The processes and the request handler for `Loom.Server.Service.start_link/2`."
  def start(%{users: nil}), do: {[], &off/1}

  def start(%{instance: instance, users: users, environment: environment}) do
    url = public_url!(environment["LOOM_PUBLIC_URL"])
    title = environment["LOOM_APPLICATION_NAME"] || ""

    :persistent_term.put(__MODULE__, %{
      instance: instance,
      users: users,
      secure: url != nil and url.scheme == "https",
      title: if(title == "", do: "Loom", else: title)
    })

    # All of it is given here, and nothing in the application's configuration.
    Application.put_env(:loom_service, Endpoint, [])

    endpoint = [
      # Open pages reconnect after a restart by loading again; who is signed in does
      # not depend on this key (Loom.Server.Users.sign_in/2).
      secret_key_base: Base.encode64(:crypto.strong_rand_bytes(48)),
      live_view: [signing_salt: Base.encode64(:crypto.strong_rand_bytes(12))],
      pubsub_server: LoomService.PubSub,
      render_errors: [formats: [html: LoomService.Dashboard.Errors], layout: false],
      check_origin: if(url, do: [URI.to_string(url)], else: :conn),
      # The API's listener passes it the requests.
      server: false
    ]

    {[{Phoenix.PubSub, name: LoomService.PubSub}, {Endpoint, endpoint}],
     &Endpoint.call(&1, Endpoint.init([]))}
  end

  @doc false
  def config, do: :persistent_term.get(__MODULE__)

  defp off(conn) do
    conn
    |> Plug.Conn.put_resp_content_type("text/plain")
    |> Plug.Conn.send_resp(
      404,
      "Loom's API is under /v1. The dashboard is off: set LOOM_USERS_FILE to turn it on.\n"
    )
  end

  defp public_url!(value) when value in [nil, ""], do: nil

  defp public_url!(value) do
    case URI.new(value) do
      {:ok,
       %{scheme: scheme, host: host, path: path, query: nil, fragment: nil, userinfo: nil} = uri}
      when scheme in ["http", "https"] and host not in [nil, ""] and path in [nil, "/"] ->
        %{uri | path: nil}

      _ ->
        raise ArgumentError,
              "LOOM_PUBLIC_URL must be like https://loom.example.com, without a path"
    end
  end
end
