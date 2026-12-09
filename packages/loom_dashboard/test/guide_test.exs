# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Dashboard.GuideTest do
  use ExUnit.Case, async: true
  import Plug.Test
  alias Loom.Dashboard.Guide

  defmodule Router do
    use Phoenix.Router
    import Loom.Dashboard.Router

    pipeline :authenticated do
      plug(:require_session)
      plug(:secret)
      plug(Plug.Session, store: :cookie, key: "guide_test", signing_salt: "guide-test")
      plug(:fetch_session)
      plug(Plug.CSRFProtection)
    end

    scope "/team" do
      pipe_through(:authenticated)
      loom_dashboard("/operations", resolver: UnusedGuideResolver)
    end

    defp require_session(conn, _) do
      if Plug.Conn.get_req_header(conn, "x-guide-test") == ["authorized"],
        do: conn,
        else: conn |> Plug.Conn.send_resp(401, "Authentication required") |> Plug.Conn.halt()
    end

    defp secret(conn, _), do: %{conn | secret_key_base: String.duplicate("g", 64)}
  end

  defp get(path) do
    conn(:get, path)
    |> Plug.Conn.put_req_header("x-guide-test", "authorized")
    |> Router.call(Router.init([]))
  end

  test "the bundled handbook uses the scoped mount and preserves only a valid workspace" do
    response =
      get("/team/operations/guide?workspace=0&command=secret&return_to=https://example.org")

    assert response.status == 200
    assert response.resp_body =~ ~s(href="/team/operations/guide/guide.css")
    assert response.resp_body =~ ~s(href="/team/operations/?workspace=0")
    refute response.resp_body =~ "{{"
    refute response.resp_body =~ "command=secret"
    refute response.resp_body =~ "https://example.org"
    assert Plug.Conn.get_resp_header(response, "cache-control") == ["private, no-store"]

    for query <- [
          "workspace[]=studio",
          "workspace=%3Cscript%3E",
          "workspace=" <> String.duplicate("x", 65)
        ] do
      response = get("/team/operations/guide?" <> query)
      assert response.status == 200
      assert response.resp_body =~ ~s(href="/team/operations/")
    end
  end

  test "guide and assets inherit the host authentication pipeline" do
    for path <- ["/team/operations/guide", "/team/operations/guide/guide.js"] do
      response = conn(:get, path) |> Router.call(Router.init([]))
      assert response.status == 401
    end
  end

  test "asset routes serve only the packaged public files" do
    for {file, type} <- [
          {"guide.css", "text/css"},
          {"guide.js", "text/javascript"},
          {"recovery.svg", "image/svg+xml"}
        ] do
      response = get("/team/operations/guide/" <> file)
      assert response.status == 200
      assert hd(Plug.Conn.get_resp_header(response, "content-type")) =~ type
      assert Plug.Conn.get_resp_header(response, "x-content-type-options") == ["nosniff"]
    end

    for name <- ["index.html", "guide.md", "runtime.exs", "unknown.svg"] do
      assert get("/team/operations/guide/" <> name).status == 404
    end
  end

  test "every dashboard help target resolves to a packaged chapter" do
    html = get("/team/operations/guide").resp_body

    for action <- [
          :index,
          :overview,
          :workflows,
          :show,
          :attention,
          :execution,
          :scheduled,
          :schedules,
          :webhooks,
          :events,
          :sessions,
          :settings,
          :organization,
          :storage
        ],
        params <- [
          %{},
          %{"view" => "usage"},
          %{"tab" => "usage"},
          %{"tab" => "output"},
          %{"resource_tab" => "capacity"}
        ] do
      chapter = Guide.chapter(action, params)
      assert html =~ ~s(id="#{chapter}")

      assert Guide.path("/nested/loom/", Map.put(params, "workspace", "studio"), chapter) ==
               "/nested/loom/guide?workspace=studio##{chapter}"
    end
  end
end
