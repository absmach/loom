# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomService.Dashboard.Controller do
  @moduledoc false
  use Phoenix.Controller, formats: [html: "Pages"]
  import Plug.Conn
  require Logger
  alias LoomService.Dashboard
  alias LoomService.Dashboard.{Access, Pages, SignIn}

  plug(:put_view, html: Pages)
  plug(:put_layout, false)

  def home(conn, _), do: redirect(conn, to: "/loom/overview")

  def sign_in(conn, params), do: sign_in_page(conn, 200, params["to"], nil)

  def create_session(conn, %{"token" => token} = params) when is_binary(token) do
    case SignIn.create(conn, String.trim(token)) do
      {:ok, conn} ->
        Logger.info("#{conn.assigns.user.name} signed in to the dashboard")
        redirect(conn, to: SignIn.destination(params["to"]))

      :error ->
        Logger.warning("Someone tried to sign in to the dashboard with an unknown token")

        case Loom.Server.Users.read(Dashboard.config().users) do
          {:ok, _, []} -> :ok
          {:ok, _, problems} -> Access.log(problems)
          {:error, problem} -> Logger.error("The users file " <> problem)
        end

        sign_in_page(conn, 401, params["to"], "No user has this token.")
    end
  end

  def create_session(conn, params),
    do: sign_in_page(conn, 400, params["to"], "Enter your token.")

  def sign_out(conn, _), do: conn |> SignIn.delete() |> redirect(to: "/sign-in")

  defp sign_in_page(conn, status, to, error) do
    conn
    |> put_status(status)
    |> put_resp_header("cache-control", "no-store")
    |> render(:sign_in, to: SignIn.destination(to), error: error, title: Dashboard.config().title)
  end

  def start(conn, params) do
    selected = {params["workflow"], params["version"]}
    start_page(conn, 200, selected, nil, command_id(), nil)
  end

  # The command ID comes from the form, so sending it twice starts one run.
  def create_run(conn, %{"input" => input, "command_id" => id} = params)
      when is_binary(input) and is_binary(id) do
    selected = {params["workflow"], params["version"]}

    with true <- id =~ ~r/\Adashboard-[A-Za-z0-9_-]{24}\z/ || {:error, %{code: :invalid_request}},
         {:ok, definition} <- fetch(selected),
         {:ok, value} <- decode(input),
         command = Loom.Workflow.submission(definition, id, id, value, []),
         {:ok, %{workflow_id: run}} <-
           Loom.submit(Dashboard.config().instance, Access.context(conn.assigns.user), command) do
      redirect(conn, to: "/loom/runs/" <> URI.encode(run, &URI.char_unreserved?/1))
    else
      {:error, error} ->
        start_page(conn, 422, selected, input, command_id(id, error), Pages.problem(error))
    end
  end

  def create_run(conn, _), do: redirect(conn, to: "/start")

  # An unknown outcome is tried again under the same ID.
  defp command_id(id, %{code: :unavailable}), do: id
  defp command_id(_, _), do: command_id()

  defp command_id,
    do: "dashboard-" <> Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false)

  defp fetch({name, version} = key) when is_binary(name) and is_binary(version) do
    with :error <- Loom.Deployments.fetch(Dashboard.config().instance, key),
         do: {:error, %{code: :unknown_workflow}}
  end

  defp fetch(_), do: {:error, %{code: :unknown_workflow}}

  defp decode(text) do
    with {:ok, value} when is_map(value) <- Jason.decode(text),
         {:ok, native} <- Loom.Server.Command.input(value) do
      {:ok, native}
    else
      {:ok, _} -> {:error, %{code: :not_an_object}}
      {:error, %Jason.DecodeError{position: at}} -> {:error, %{code: :not_json, position: at}}
      {:error, %{code: _} = error} -> {:error, error}
      {:error, code} -> {:error, %{code: code}}
    end
  end

  defp start_page(conn, status, selected, input, command_id, error) do
    if Access.may?(conn.assigns.user, :submit) do
      instance = Dashboard.config().instance
      keys = instance |> Loom.Deployments.active() |> Map.keys() |> Enum.sort()

      {key, definition} =
        with true <- selected in keys,
             {:ok, definition} <- Loom.Deployments.fetch(instance, selected) do
          {selected, definition}
        else
          _ -> {nil, nil}
        end

      conn
      |> put_status(status)
      |> put_resp_header("cache-control", "no-store")
      |> render(:start,
        keys: keys,
        selected: key,
        definition: definition,
        input: input || Pages.example_input(definition),
        command_id: command_id,
        error: error,
        user: conn.assigns.user
      )
    else
      conn |> put_status(403) |> render(:forbidden, %{})
    end
  end
end
