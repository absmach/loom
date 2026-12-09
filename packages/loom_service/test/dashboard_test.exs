# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomService.DashboardTest do
  # The dashboard on the API's own listener, with people from a users file. In memory;
  # scripts/check_durable_server.py signs in to the release on PostgreSQL and kills it.
  use ExUnit.Case, async: false
  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  alias Loom.Server.{LiveFolder, Service}
  alias LoomService.Dashboard
  alias LoomService.Dashboard.{Access, Endpoint}

  @endpoint Endpoint
  @moduletag :tmp_dir
  @moduletag :capture_log

  setup %{tmp_dir: dir} do
    workflows = Path.join(dir, "workflows")
    File.mkdir_p!(workflows)
    File.write!(Path.join(workflows, "review.json"), Jason.encode!(definition("review")))

    users = Path.join(dir, "users")

    write = fn lines -> File.write!(users, Enum.map_join(lines, "\n", &line/1)) end
    write.(~w(vera:viewer milo:member ana:operator))

    environment =
      for kind <- ~w(app worker), into: %{} do
        file = Path.join(dir, kind <> ".token")
        File.write!(file, token(kind))
        {"LOOM_#{String.upcase(kind)}_TOKEN_FILE", file}
      end

    environment =
      Map.merge(environment, %{
        "LOOM_WORKFLOWS" => workflows,
        "LOOM_USERS_FILE" => users,
        "LOOM_PG_HOST" => "127.0.0.1",
        "LOOM_PG_DATABASE" => "loom",
        "LOOM_PG_USERNAME" => "loom_runtime",
        "LOOM_PG_PASSWORD" => "secret",
        "LOOM_PG_TLS" => "local",
        "LOOM_HTTP_PORT" => "0"
      })

    %{environment: environment, write: write, workflows: workflows}
  end

  defp token(name), do: String.pad_trailing(name <> "-", 40, "x")

  defp line(user) do
    [name, role] = String.split(user, ":")
    "#{name} #{role} #{token(name)}"
  end

  defp definition(name) do
    %{
      "schema_version" => 1,
      "name" => name,
      "description" => "Reviews a text.",
      "definition_version" => "1",
      "policy_version" => "1",
      "input_schema" => %{
        "type" => "object",
        "properties" => %{"title" => %{"type" => "string", "minLength" => 1}},
        "required" => ["title"]
      },
      "limits" => %{
        "max_steps" => 2,
        "max_attempts" => 3,
        "max_duration_ms" => 600_000,
        "max_output_bytes" => 4096,
        "max_cost_microunits" => 0
      },
      "steps" => [
        %{
          "id" => "draft",
          "kind" => "operation",
          "dependencies" => [],
          "operation" => "agent.draft",
          "operation_version" => "1",
          "input" => %{}
        }
      ]
    }
  end

  # What Service.start_link/2 starts, on in-memory storage.
  defp serve(environment) do
    options = Service.options!(environment)
    name = options[:instance][:name]
    id = "dashboard-#{System.unique_integer([:positive])}"
    start_supervised!({Loom, Keyword.merge(options[:instance], storage: :ets, id: id)})
    start_supervised!({LiveFolder, [instance: name, interval_ms: 20] ++ options[:folder]})

    {children, plug} =
      Dashboard.start(%{
        instance: name,
        users: environment["LOOM_USERS_FILE"],
        environment: environment
      })

    for child <- children, do: start_supervised!(child)
    server = start_supervised!({Loom.Server, [instance: name, browser: plug] ++ options[:server]})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    %{url: "http://127.0.0.1:#{port}", instance: name}
  end

  defp sign_in(name, params \\ %{}) do
    post(build_conn(), "/sign-in", Map.put(params, "token", token(name)))
  end

  # A browser with the cookies `conn` was sent.
  defp browser(conn), do: recycle(conn)

  defp http(url, options \\ []) do
    headers = for {k, v} <- options[:headers] || [], do: {to_charlist(k), to_charlist(v)}

    {:ok, {{_, status, _}, headers, body}} =
      :httpc.request(:get, {to_charlist(url), headers}, [autoredirect: false],
        body_format: :binary
      )

    {status, Map.new(headers, fn {k, v} -> {to_string(k), to_string(v)} end), body}
  end

  test "one address serves the API, the sign-in page and the assets", c do
    %{url: url} = serve(c.environment)
    assert {200, _, ~s({"ready":true})} = http(url <> "/health/ready")
    assert {401, %{"content-type" => "application/json" <> _}, _} = http(url <> "/v1/runs")

    assert {200, _, _} =
             http(url <> "/v1/runs", headers: [{"authorization", "Bearer " <> token("app")}])

    assert {302, %{"location" => "/sign-in"}, _} = http(url <> "/")

    assert {302, %{"location" => "/sign-in?to=%2Floom%2Fruns%2Fwf-1%3Ftab%3Dusage"}, _} =
             http(url <> "/loom/runs/wf-1?tab=usage")

    assert {200, headers, page} = http(url <> "/sign-in")
    assert page =~ "Sign in to Loom"
    assert headers["content-security-policy"] =~ "default-src 'self'"
    assert headers["cache-control"] == "no-store"

    # Everything the pages load is there.
    for asset <-
          Regex.scan(~r/(?:src|href)="(\/[^"]+\.(?:js|css|svg))"/, page, capture: :all_but_first) do
      assert {200, _, _} = http(url <> hd(asset))
    end

    assert page =~ "/assets/app.js"
    assert {200, _, _} = http(url <> "/loom-assets/v1/hooks.js")
    # A bearer token is for the API; the pages take a session only.
    assert {302, _, _} =
             http(url <> "/loom", headers: [{"authorization", "Bearer " <> token("ana")}])

    assert {404, _, _} = http(url <> "/unknown")
  end

  test "without a users file there is no dashboard, and the API is unchanged", c do
    %{url: url} = serve(Map.delete(c.environment, "LOOM_USERS_FILE"))

    for path <- ["/", "/loom", "/sign-in"],
        do: assert({404, _, "Loom's API" <> _} = http(url <> path))

    assert {401, _, _} = http(url <> "/v1/runs")
  end

  test "people sign in with their token and land where they were going", c do
    serve(c.environment)
    conn = sign_in("nobody")
    assert html_response(conn, 401) =~ "No user has this token."
    refute conn.resp_cookies["loom_user"]
    # The tokens of applications and workers are not people.
    for name <- ~w(app worker), do: assert(sign_in(name).status == 401)

    conn = sign_in("vera", %{"to" => "/loom/runs?view=all"})
    assert redirected_to(conn) == "/loom/runs?view=all"
    cookie = conn.resp_cookies["loom_user"]
    assert %{http_only: true, same_site: "Lax", secure: false} = cookie
    refute cookie.value =~ token("vera")

    for to <- [
          "https://evil.example",
          "//evil.example",
          "/loom/..//evil.example",
          "/v1/runs",
          "/loom/\\evil",
          "/loom\r\nx"
        ] do
      assert redirected_to(sign_in("vera", %{"to" => to})) == "/"
    end

    assert {:ok, _, html} = live(browser(conn), "/loom/overview")
    assert html =~ "vera"
  end

  test "a form from another site is refused", c do
    %{url: url} = serve(c.environment)

    for path <- ["/sign-in", "/sign-out", "/start"] do
      {:ok, {{_, status, _}, _, _}} =
        :httpc.request(
          :post,
          {to_charlist(url <> path), [], ~c"application/x-www-form-urlencoded",
           "token=" <> token("ana")},
          [autoredirect: false],
          []
        )

      assert status == 403
    end
  end

  test "an open page ends when the person's line is removed, or they sign out", c do
    serve(c.environment)
    vera = sign_in("vera")
    milo = sign_in("milo")
    {:ok, view, _} = live(browser(vera), "/loom")
    {:ok, other, _} = live(browser(milo), "/loom")

    c.write.(~w(milo:member ana:operator))
    assert_redirect(view, "/sign-in", 3000)
    assert redirected_to(get(browser(vera), "/loom")) =~ "/sign-in"
    assert has_element?(other, "#start-run")

    Endpoint.subscribe("session:" <> session_id(c, milo))
    out = post(browser(milo), "/sign-out")
    assert redirected_to(out) == "/sign-in"
    assert_receive %{event: "disconnect"}
    assert redirected_to(get(browser(out), "/loom")) =~ "/sign-in"
  end

  defp session_id(c, conn) do
    {:ok, _, id} =
      Loom.Server.Users.session(
        c.environment["LOOM_USERS_FILE"],
        conn.resp_cookies["loom_user"].value
      )

    id
  end

  test "people stay signed in when the server restarts", c do
    serve(c.environment)
    page = get(browser(sign_in("vera")), "/loom")
    assert html_response(page, 200) =~ "vera"
    before = Endpoint.config(:secret_key_base)

    stop_supervised!(Endpoint)

    {children, _} =
      Dashboard.start(%{
        instance: Service.Instance,
        users: c.environment["LOOM_USERS_FILE"],
        environment: c.environment
      })

    start_supervised!(List.last(children))
    assert Endpoint.config(:secret_key_base) != before
    assert {:ok, _, html} = live(browser(page), "/loom")
    assert html =~ "vera"
  end

  test "a member starts a run from the form, once", c do
    %{instance: instance} = serve(c.environment)
    milo = sign_in("milo")

    assert html_response(get(browser(milo), "/start"), 200) =~
             "/start?workflow=review&amp;version=1"

    page = html_response(get(browser(milo), "/start?workflow=review&version=1"), 200)
    assert page =~ "Reviews a text."
    # The first input comes from the workflow's schema.
    assert page =~ "&quot;title&quot;: &quot;&quot;"
    [id] = Regex.run(~r/name="command_id" value="([^"]+)"/, page, capture: :all_but_first)

    start = fn who, input, id ->
      post(browser(who), "/start", %{
        "workflow" => "review",
        "version" => "1",
        "input" => input,
        "command_id" => id
      })
    end

    for {input, problem} <- [
          {"{", "not valid JSON"},
          {"[]", "must be a JSON object"},
          {~s({"title": 1}), "not what the workflow accepts, at title"},
          {~s({}), "not what the workflow accepts"}
        ] do
      refused = html_response(start.(milo, input, id), 422)
      assert refused =~ problem
      # What was typed stays.
      assert refused =~ Plug.HTML.html_escape(input)
    end

    assert html_response(start.(milo, "{}", "another-id"), 422) =~ "invalid request"
    "/loom/runs/" <> run = redirected_to(start.(milo, ~s({"title": "Otters"}), id))
    assert redirected_to(start.(milo, ~s({"title": "Otters"}), id)) == "/loom/runs/" <> run
    context = Service.context("app", "milo")
    assert {:ok, %{workflows: [%{workflow_id: ^run}]}} = Loom.list(instance, context, limit: 10)

    vera = sign_in("vera")
    assert html_response(get(browser(vera), "/start"), 403) =~ "Your role is viewer"
    assert html_response(start.(vera, ~s({"title": "x"}), id), 403)
    assert {:ok, %{workflows: [_]}} = Loom.list(instance, context, limit: 10)
  end

  test "each role is offered what it may do, and the decision carries the person's name", c do
    File.write!(
      Path.join(c.workflows, "gate.json"),
      Jason.encode!(%{
        Map.delete(definition("gated"), "input_schema")
        | "steps" => [
            %{
              "id" => "ok",
              "kind" => "gate",
              "dependencies" => [],
              "policy" => "A person agrees."
            }
          ]
      })
    )

    %{instance: instance} = serve(c.environment)
    context = Service.context("app", "milo")
    {:ok, gated} = Loom.Deployments.fetch(instance, {"gated", "1"})

    {:ok, %{workflow_id: run}} =
      Loom.submit(instance, context, Loom.Workflow.submission(gated, "g1", "g1", %{}, []))

    wait(fn ->
      match?({:ok, %{status: :waiting_for_approval}}, Loom.get(instance, context, run))
    end)

    {:ok, view, _} = live(browser(sign_in("vera")), "/loom/runs/" <> run)
    refute has_element?(view, "#action-approve")
    refute has_element?(view, "#action-cancel")

    {:ok, view, _} = live(browser(sign_in("milo")), "/loom/runs/" <> run)
    assert has_element?(view, "#action-cancel")
    view |> element("#action-approve") |> render_click()
    view |> element("form[phx-submit=confirm_action]") |> render_submit()
    wait(fn -> match?({:ok, %{status: :completed}}, Loom.get(instance, context, run)) end)
    {:ok, %{events: events}} = Loom.events(instance, context, run)
    assert Enum.any?(events, &(inspect(&1) =~ "gate" and inspect(&1) =~ ~s("milo")))

    # The settings of the whole server are the operators'.
    access = fn name ->
      {:ok, access} = Access.resolve(%{"user" => sign_in(name).resp_cookies["loom_user"].value})
      access
    end

    for {name, offered} <- [vera: [], milo: [], ana: [:set_budget]] do
      access = access.(to_string(name))
      assert Access.budget_actions(access) == offered
      allowed = if(offered == [], do: {:error, :forbidden}, else: :ok)
      assert Access.authorize_action(:set_budget, access, %{}) == allowed
      refute inspect(access) =~ token(to_string(name))
    end
  end

  test "the workflows, the folder's state and the people are shown", c do
    serve(c.environment)
    ana = sign_in("ana")
    {:ok, view, html} = live(browser(ana), "/loom/workflows")
    assert html =~ "Reviews a text."
    assert has_element?(view, ~s(a[href="/start?workflow=review&version=1"]), "Start a run")

    {:ok, view, _} = live(browser(ana), "/loom/settings?settings_tab=data")
    assert render(view) =~ "Workflows folder"
    File.write!(Path.join(c.workflows, "broken.json"), "{")
    wait(fn -> render(view) =~ "Not deployed" end)

    {:ok, _, html} = live(browser(ana), "/loom/organization")
    for name <- ~w(vera milo ana), do: assert(html =~ name)
    {:ok, _, html} = live(browser(sign_in("vera")), "/loom/organization")
    refute html =~ "milo"
    for name <- ~w(vera milo ana), do: refute(html =~ token(name))
  end

  test "neither a token nor a session is logged", c do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        serve(c.environment)
        vera = sign_in("vera")
        {:ok, view, _} = live(browser(vera), "/loom/overview")
        render(view)
        sign_in("somebody-else")
        send(self(), {:session, vera.resp_cookies["loom_user"].value})
      end)

    assert_received {:session, session}
    assert log =~ "vera signed in" and log =~ "unknown token"
    for secret <- [session, token("vera"), token("somebody-else")], do: refute(log =~ secret)
  end

  test "every page opens for every role", c do
    serve(c.environment)

    for name <- ~w(vera milo ana),
        signed_in = sign_in(name),
        page <-
          ~w(/ /overview /events /scheduled /storage /settings /organization /webhooks /workflows /execution /sessions /attention /schedules) ++
            ["/?view=usage", "/?view=all", "/execution?resource_tab=capacity"] do
      assert {:ok, view, _} = live(browser(signed_in), "/loom" <> page)
      html = render(view)

      unless page == "/storage" and name != "ana",
        do: refute(html =~ ~s(role="alert" class="loom-error"), name <> page)
    end
  end

  test "a public address is checked and makes the cookies HTTPS-only", c do
    start = fn url ->
      Dashboard.start(%{
        instance: Service.Instance,
        users: c.environment["LOOM_USERS_FILE"],
        environment: %{"LOOM_PUBLIC_URL" => url}
      })
    end

    {[_, {Endpoint, options}], _} = start.("https://loom.example.com/")
    assert options[:check_origin] == ["https://loom.example.com"]
    assert Endpoint.session_options()[:secure]
    {[_, {Endpoint, options}], _} = start.("")
    assert options[:check_origin] == :conn
    refute Endpoint.session_options()[:secure]

    for url <- [
          "loom.example.com",
          "https://loom.example.com/loom",
          "ftp://x",
          "https://a@b",
          "https://"
        ],
        do: assert_raise(ArgumentError, ~r/LOOM_PUBLIC_URL/, fn -> start.(url) end)
  end

  defp wait(check) do
    Enum.find_value(1..300, fn _ -> check.() || (Process.sleep(10) && nil) end) ||
      flunk("timed out")
  end
end
