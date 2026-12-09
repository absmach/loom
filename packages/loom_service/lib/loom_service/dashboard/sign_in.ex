# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomService.Dashboard.SignIn do
  @moduledoc """
  Who is signed in. The `loom_user` cookie holds the session that
  `Loom.Server.Users.sign_in/2` signed; it is checked against the users file for every
  request, and by every open page each second.
  """
  @behaviour Plug
  import Plug.Conn
  alias Loom.Server.Users
  alias LoomService.Dashboard
  alias LoomService.Dashboard.Endpoint

  @cookie "loom_user"
  @max_age 30 * 24 * 3600

  @impl true
  def init(:require), do: :require

  @impl true
  def call(conn, :require) do
    conn = fetch_cookies(conn)
    session = conn.cookies[@cookie]

    case Users.session(Dashboard.config().users, session) do
      {:ok, user, id} ->
        conn = assign(conn, :user, user)
        # What the dashboard's live pages start from.
        if get_session(conn, "user") == session,
          do: conn,
          else: conn |> put_session("user", session) |> put_session("live_socket_id", topic(id))

      :error ->
        conn |> refuse() |> halt()
    end
  end

  defp refuse(%{method: method} = conn) when method in ["GET", "HEAD"] do
    to = conn.request_path <> if(conn.query_string == "", do: "", else: "?" <> conn.query_string)

    path =
      if home?(conn.request_path), do: "/sign-in", else: "/sign-in?" <> URI.encode_query(to: to)

    Phoenix.Controller.redirect(conn, to: path)
  end

  defp refuse(conn), do: Phoenix.Controller.redirect(conn, to: "/sign-in")

  defp home?(path), do: path in ["/", "/loom", "/loom/"]

  @doc "Sign in with a token: `{:ok, conn}` or `:error`."
  def create(conn, token) do
    with {:ok, user, session} <- Users.sign_in(Dashboard.config().users, token) do
      {:ok,
       conn
       |> assign(:user, user)
       |> configure_session(renew: true)
       |> clear_session()
       |> put_resp_cookie(@cookie, session, [max_age: @max_age] ++ cookie_options())}
    end
  end

  @doc "Sign out this browser, also in its other open pages."
  def delete(conn) do
    conn = fetch_cookies(conn)

    with {:ok, _, id} <- Users.session(Dashboard.config().users, conn.cookies[@cookie]),
         do: Endpoint.broadcast(topic(id), "disconnect", %{})

    conn
    |> clear_session()
    |> configure_session(drop: true)
    |> delete_resp_cookie(@cookie, cookie_options())
  end

  defp topic(id), do: "session:" <> id

  defp cookie_options,
    do: [http_only: true, same_site: "Lax", secure: Dashboard.config().secure]

  @doc "The page to go to after signing in: one of the server's own, or the start page."
  def destination(path) when is_binary(path) do
    if path =~ ~r/\A\/(loom|start)([\/?][!-~]*)?\z/ and not (path =~ ~r/[\\]|\/\//),
      do: path,
      else: "/"
  end

  def destination(_), do: "/"
end
