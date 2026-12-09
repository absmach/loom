# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule LoomHTTPTest do
  # The built-in HTTP step against a local responder the test drives request by
  # request: allowlisted destinations, secrets and idempotency keys added at send
  # time, retries, final failures and lost responses.
  use ExUnit.Case, async: false

  defmodule Policy do
    @behaviour Loom.Authorization
    def authorize(_, _, _, _), do: :allow
  end

  defmodule Quote do
    @behaviour Loom.Operation
    def execute(envelope, _),
      do: Loom.Operation.result(envelope, :completed, %{"amount" => 42}, receipt_ref: "q")
  end

  # Accepts connections and hands each parsed request to the owner, which
  # answers `{status, headers, body}` or `:close`.
  defmodule Responder do
    # With `tls` (server certificate options) it serves HTTPS.
    def start(owner, tls \\ nil) do
      opts = [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}]
      t = if tls, do: :ssl, else: :gen_tcp
      {:ok, listen} = if tls, do: :ssl.listen(0, opts ++ tls), else: :gen_tcp.listen(0, opts)
      {:ok, {_, port}} = if tls, do: :ssl.sockname(listen), else: :inet.sockname(listen)
      pid = spawn(fn -> accept(t, listen, owner) end)
      :ok = t.controlling_process(listen, pid)
      Process.put(:loom_test_transport, t)
      {port, pid}
    end

    defp accept(t, listen, owner) do
      Process.put(:loom_test_transport, t)

      case open(t, listen) do
        {:ok, socket} ->
          serve(socket, owner)
          accept(t, listen, owner)

        {:error, :closed} ->
          :ok

        _ ->
          accept(t, listen, owner)
      end
    end

    defp open(:gen_tcp, listen), do: :gen_tcp.accept(listen)

    defp open(:ssl, listen) do
      with {:ok, socket} <- :ssl.transport_accept(listen), do: :ssl.handshake(socket, 5_000)
    end

    defp t, do: Process.get(:loom_test_transport)

    defp serve(socket, owner) do
      case read(socket, "") do
        {:ok, request} ->
          send(owner, {:http, request, self()})

          receive do
            :close ->
              t().close(socket)

            {:raw, bytes} ->
              t().send(socket, bytes)
              t().close(socket)

            {status, headers, body} ->
              head =
                Enum.map_join(
                  [{"content-length", byte_size(body)}, {"connection", "close"} | headers],
                  fn {k, v} -> "#{k}: #{v}\r\n" end
                )

              t().send(socket, "HTTP/1.1 #{status} X\r\n#{head}\r\n#{body}")
              t().close(socket)
          end

        _ ->
          t().close(socket)
      end
    end

    defp read(socket, acc) do
      case :binary.split(acc, "\r\n\r\n") do
        [head, rest] ->
          [line | lines] = String.split(head, "\r\n")
          [method, target, _] = String.split(line, " ")

          headers =
            Map.new(lines, fn l ->
              [k, v] = String.split(l, ":", parts: 2)
              {String.downcase(k), String.trim(v)}
            end)

          length = String.to_integer(Map.get(headers, "content-length", "0"))
          {:ok, body} = rest_of(socket, rest, length)
          {:ok, %{method: method, target: target, headers: headers, body: body}}

        [_] ->
          case t().recv(socket, 0, 5_000) do
            {:ok, more} -> read(socket, acc <> more)
            error -> error
          end
      end
    end

    defp rest_of(_, rest, length) when byte_size(rest) >= length, do: {:ok, rest}

    defp rest_of(socket, rest, length) do
      {:ok, more} = t().recv(socket, 0, 5_000)
      rest_of(socket, rest <> more, length)
    end
  end

  @context %{
    schema_version: 1,
    scope: %{application: "sdk", tenant: "t", resource: "http"},
    actor: %{id: "user", authority_ref: "grant"}
  }

  @limits %{
    max_steps: 8,
    max_attempts: 4,
    max_duration_ms: 60_000,
    max_output_bytes: 8192,
    max_cost_microunits: 0
  }

  setup do
    System.put_env("LOOM_HTTP_TEST_TOKEN", "s3cret")
    {port, responder} = Responder.start(self())
    on_exit(fn -> Process.exit(responder, :kill) end)
    base = "http://127.0.0.1:#{port}/api"

    billing =
      Loom.HTTP.operation(
        base_url: base,
        allow: [{"POST", "/v1/charges"}, {"GET", "/v1/charges/*"}, {"GET", "/v1/files/**"}],
        headers: %{"Authorization" => {:env, "LOOM_HTTP_TEST_TOKEN", "Bearer "}},
        idempotency_header: "Idempotency-Key",
        timeout_ms: 2_000
      )

    mailer =
      Loom.HTTP.operation(base_url: base, allow: [{"POST", "/v1/send"}], timeout_ms: 2_000)

    small =
      Loom.HTTP.operation(base_url: base, allow: [{"GET", "/**"}], max_response_bytes: 10)

    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         fault_injection: true,
         operations: %{
           {"quote", "1"} => %{module: Quote, options: %{}, effect: :read_only},
           {"http.billing", "1"} => billing,
           {"http.mailer", "1"} => mailer,
           {"http.small", "1"} => small
         }}
      )

    %{i: i, billing: billing, mailer: mailer}
  end

  defp new(name),
    do: Loom.Workflow.new(name, definition_version: "1", policy_version: "1", limits: @limits)

  defp submit(i, definition, id) do
    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(definition, id, id, %{"order" => id}))

    run
  end

  defp step(run, id), do: Enum.find(run.steps, &(&1.id == id))

  defp until(i, run, check, tries \\ 250) do
    {:ok, snap} = Loom.get(i, @context, run)

    cond do
      check.(snap) -> {:ok, snap}
      tries == 0 -> flunk("#{run} never got there: #{inspect(snap.steps)}")
      true -> Process.sleep(20) && until(i, run, check, tries - 1)
    end
  end

  defp json(%{body: body}), do: :json.decode(body)

  defp ec, do: [key: {:namedCurve, :secp256r1}, digest: :sha256]

  test "a charge is sent with its secret and one idempotency key, retried, then fetched", c do
    d =
      new("charge")
      |> Loom.Workflow.operation("quote", "quote", "1")
      |> Loom.Workflow.http("charge", "http.billing",
        method: "POST",
        path: "/v1/charges",
        body: %{"currency" => "EUR"},
        from: %{"body.amount" => ["dependencies", "quote", "amount"]},
        dependencies: ["quote"],
        retry: %{max_attempts: 3, initial_delay_ms: 10}
      )
      |> Loom.Workflow.http("fetch", "http.billing",
        method: "GET",
        path: "/v1/charges/{id}",
        from: %{"params.id" => ["dependencies", "charge", "body", "id"]},
        dependencies: ["charge"]
      )

    run = submit(c.i, d, "order-1")

    assert_receive {:http, first, from}, 5_000
    assert first.method == "POST" and first.target == "/api/v1/charges"
    assert first.headers["authorization"] == "Bearer s3cret"
    assert first.headers["content-type"] == "application/json"
    assert "loom_" <> key = first.headers["idempotency-key"]
    assert byte_size(key) == 40
    assert json(first) == %{"currency" => "EUR", "amount" => 42}
    send(from, {503, [{"retry-after", "0"}], ""})

    # The retry carries the same key, so the provider charges once.
    assert_receive {:http, second, from}, 5_000
    assert second.headers["idempotency-key"] == first.headers["idempotency-key"]
    send(from, {200, [{"content-type", "application/json"}], ~s({"id":"ch 1/x","ok":true})})

    assert_receive {:http, fetch, from}, 5_000
    assert fetch.method == "GET" and fetch.target == "/api/v1/charges/ch%201%2Fx"
    refute Map.has_key?(fetch.headers, "idempotency-key")
    send(from, {200, [{"content-type", "text/plain"}, {"x-other", "1"}], "paid"})

    {:ok, done} = Loom.Testing.await_status(c.i, @context, run, :completed, timeout: 10_000)
    charge = step(done, "charge")
    assert charge.attempt_count == 2

    assert charge.output == %{
             "status" => 200,
             "headers" => %{"content-type" => "application/json"},
             "body" => %{"id" => "ch 1/x", "ok" => true}
           }

    assert step(done, "fetch").output["body"] == "paid"

    # The secret was sent, never recorded.
    {:ok, events} = Loom.events(c.i, @context, run)
    {:ok, attempts} = Loom.attempts(c.i, @context, run)
    refute inspect({done, events, attempts}, limit: :infinity) =~ "s3cret"

    # Another run (here a rewind) gets another key.
    {:ok, %{workflow_id: again}} =
      Loom.rewind(c.i, @context, %{
        schema_version: 1,
        command_id: "again",
        workflow_id: run,
        step_id: "charge"
      })

    assert_receive {:http, third, from}, 5_000
    refute third.headers["idempotency-key"] == first.headers["idempotency-key"]
    send(from, {200, [{"content-type", "application/json"}], ~s({"id":"ch_2"})})
    assert_receive {:http, _, from}, 5_000
    send(from, {200, [], ""})
    {:ok, _} = Loom.Testing.await_status(c.i, @context, again, :completed, timeout: 10_000)
  end

  test "a request the destination does not allow fails without being sent", c do
    for {id, method, path} <- [
          {"verb", "DELETE", "/v1/charges/x"},
          {"other", "GET", "/v2/charges/x"},
          {"climb", "GET", "/v1/charges/../admin"},
          {"deep", "GET", "/v1/charges/a/b"},
          {"query", "GET", "/v1/charges/x?admin=1"}
        ] do
      d =
        new("blocked-" <> id)
        |> Loom.Workflow.http("call", "http.billing", method: method, path: path)

      run = submit(c.i, d, "blocked-" <> id)
      {:ok, failed} = Loom.Testing.await_status(c.i, @context, run, :failed, timeout: 10_000)
      assert step(failed, "call").output["error"] in ["destination_not_allowed", "invalid_path"]
    end

    # A step cannot replace the host's credentials or the idempotency key.
    for header <- ["Authorization", "idempotency-key", "Host"] do
      d =
        new("header")
        |> Loom.Workflow.http("call", "http.billing",
          method: "GET",
          path: "/v1/charges/x",
          headers: %{header => "mine"}
        )

      run = submit(c.i, d, "header-" <> header)
      {:ok, failed} = Loom.Testing.await_status(c.i, @context, run, :failed, timeout: 10_000)
      assert step(failed, "call").output["error"] == "header_not_allowed"
    end

    refute_received {:http, _, _}

    # `**` allows any deeper path.
    d =
      new("files")
      |> Loom.Workflow.http("call", "http.billing", method: "GET", path: "/v1/files/a/b.txt")

    run = submit(c.i, d, "files")
    assert_receive {:http, %{target: "/api/v1/files/a/b.txt"}, from}, 5_000
    send(from, {200, [], <<255, 0>>})
    {:ok, done} = Loom.Testing.await_status(c.i, @context, run, :completed, timeout: 10_000)
    assert step(done, "call").output["body_base64"] == Base.encode64(<<255, 0>>)
  end

  test "a 4xx is final, accepted statuses complete, and a missing secret is not sent", c do
    get = fn name, extra ->
      new(name)
      |> Loom.Workflow.http(
        "call",
        "http.billing",
        [method: "GET", path: "/v1/charges/x", retry: %{max_attempts: 3, initial_delay_ms: 10}] ++
          extra
      )
    end

    run = submit(c.i, get.("missing", []), "missing")
    assert_receive {:http, _, from}, 5_000
    send(from, {404, [{"content-type", "application/json"}], ~s({"error":"no"})})
    {:ok, failed} = Loom.Testing.await_status(c.i, @context, run, :failed, timeout: 10_000)
    assert step(failed, "call").attempt_count == 1
    assert step(failed, "call").output["status"] == 404
    refute_receive {:http, _, _}, 200

    run = submit(c.i, get.("absent", accept: [404]), "absent")
    assert_receive {:http, _, from}, 5_000
    send(from, {404, [], ""})
    {:ok, done} = Loom.Testing.await_status(c.i, @context, run, :completed, timeout: 10_000)
    assert step(done, "call").output == %{"status" => 404, "headers" => %{}, "body" => :null}

    System.delete_env("LOOM_HTTP_TEST_TOKEN")
    run = submit(c.i, get.("unset", []), "unset")
    {:ok, failed} = Loom.Testing.await_status(c.i, @context, run, :failed, timeout: 10_000)

    assert step(failed, "call").output == %{
             "error" => "secret_unavailable",
             "detail" => "authorization"
           }

    refute_received {:http, _, _}
  end

  test "a lost response is resent only to a deduplicating destination", c do
    charge =
      new("lost")
      |> Loom.Workflow.http("call", "http.billing",
        method: "POST",
        path: "/v1/charges",
        body: %{},
        retry: %{max_attempts: 3, initial_delay_ms: 10}
      )

    run = submit(c.i, charge, "lost")
    assert_receive {:http, first, from}, 5_000
    send(from, :close)
    assert_receive {:http, second, from}, 5_000
    assert second.headers["idempotency-key"] == first.headers["idempotency-key"]
    send(from, {201, [], ""})
    {:ok, _} = Loom.Testing.await_status(c.i, @context, run, :completed, timeout: 10_000)

    # Without a key the request may have been performed: Loom does not send it twice.
    mail =
      new("mail")
      |> Loom.Workflow.http("call", "http.mailer", method: "POST", path: "/v1/send", body: %{})

    run = submit(c.i, mail, "mail")
    assert_receive {:http, sent, from}, 5_000
    refute Map.has_key?(sent.headers, "idempotency-key")
    send(from, :close)
    {:ok, _} = Loom.Testing.await_status(c.i, @context, run, :suspended, timeout: 10_000)
    refute_receive {:http, _, _}, 300
  end

  test "a lost result is settled by inspection only at a deduplicating destination", c do
    charge =
      new("unsure")
      |> Loom.Workflow.http("call", "http.billing",
        method: "POST",
        path: "/v1/charges",
        body: %{}
      )

    {:ok, _} =
      Loom.Testing.inject_fault(c.i, %{kind: :outcome, step: "call", outcome: :uncertain})

    run = submit(c.i, charge, "unsure")
    assert_receive {:http, first, from}, 5_000
    send(from, {201, [], ""})
    {:ok, held} = Loom.Testing.await_status(c.i, @context, run, :suspended, timeout: 10_000)
    [attempt] = step(held, "call").attempts

    # The request carried the step's idempotency key: sending it again is safe.
    {:ok, _} =
      Loom.reconcile(
        c.i,
        @context,
        Loom.Workflow.reconciliation(held, "call", attempt.attempt_id, "inspect")
      )

    {:ok, checked} =
      until(c.i, run, fn s ->
        hd(step(s, "call").attempts).reconciliation.status == :checked
      end)

    assert hd(step(checked, "call").attempts).reconciliation.outcome == :safely_retryable

    {:ok, _} =
      Loom.retry(c.i, @context, Loom.Workflow.retry(checked, "call", attempt.attempt_id, "again"))

    assert_receive {:http, second, from}, 5_000
    assert second.headers["idempotency-key"] == first.headers["idempotency-key"]
    send(from, {201, [], ""})
    {:ok, _} = Loom.Testing.await_status(c.i, @context, run, :completed, timeout: 10_000)

    # Without a key Loom cannot tell whether the request was performed.
    mail =
      new("unsure-mail")
      |> Loom.Workflow.http("call", "http.mailer", method: "POST", path: "/v1/send", body: %{})

    {:ok, _} =
      Loom.Testing.inject_fault(c.i, %{kind: :outcome, step: "call", outcome: :uncertain})

    run = submit(c.i, mail, "unsure-mail")
    assert_receive {:http, _, from}, 5_000
    send(from, {201, [], ""})
    {:ok, held} = Loom.Testing.await_status(c.i, @context, run, :suspended, timeout: 10_000)
    [attempt] = step(held, "call").attempts

    {:ok, _} =
      Loom.reconcile(
        c.i,
        @context,
        Loom.Workflow.reconciliation(held, "call", attempt.attempt_id, "inspect")
      )

    {:ok, checked} =
      until(c.i, run, fn s ->
        hd(step(s, "call").attempts).reconciliation.status == :checked
      end)

    assert hd(step(checked, "call").attempts).reconciliation.outcome == :uncertain
    refute_receive {:http, _, _}, 300
  end

  test "chunked and close-delimited responses are read up to the size limit", c do
    get = fn id ->
      run =
        submit(
          c.i,
          new("small")
          |> Loom.Workflow.http("call", "http.small", method: "GET", path: "/" <> id),
          id
        )

      assert_receive {:http, %{target: "/api/" <> ^id}, from}, 5_000
      {run, from}
    end

    {run, from} = get.("chunked")

    send(
      from,
      {:raw,
       "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ntransfer-encoding: chunked\r\n\r\n" <>
         "4\r\n{\"a\"\r\n3;x=1\r\n:1}\r\n0\r\n\r\n"}
    )

    {:ok, done} = Loom.Testing.await_status(c.i, @context, run, :completed, timeout: 10_000)
    assert step(done, "call").output["body"] == %{"a" => 1}

    {run, from} = get.("closed")
    send(from, {:raw, "HTTP/1.1 200 OK\r\n\r\nshort"})
    {:ok, done} = Loom.Testing.await_status(c.i, @context, run, :completed, timeout: 10_000)
    assert step(done, "call").output["body"] == "short"

    for {id, response} <- [
          {"sized", "HTTP/1.1 200 OK\r\ncontent-length: 11\r\n\r\n01234567890"},
          {"stream", "HTTP/1.1 200 OK\r\n\r\n01234567890"},
          {"chunks",
           "HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n6\r\n012345\r\n6\r\n678901\r\n0\r\n\r\n"}
        ] do
      {run, from} = get.(id)
      send(from, {:raw, response})
      {:ok, failed} = Loom.Testing.await_status(c.i, @context, run, :failed, timeout: 10_000)
      assert step(failed, "call").output == %{"error" => "response_too_large"}
      assert step(failed, "call").attempt_count == 1
    end

    # A malformed response is a lost one: a read-only request is retried.
    {run, from} = get.("garbage")
    send(from, {:raw, "nonsense\r\n\r\n"})
    {:ok, failed} = Loom.Testing.await_status(c.i, @context, run, :failed, timeout: 10_000)
    assert step(failed, "call").output == %{"error" => "response_lost"}
  end

  test "an https destination verifies the server's certificate", c do
    certs =
      :public_key.pkix_test_data(%{
        server_chain: %{root: ec(), intermediates: [], peer: ec()},
        client_chain: %{root: ec(), intermediates: [], peer: ec()}
      })

    {port, responder} = Responder.start(self(), certs.server_config)
    on_exit(fn -> Process.exit(responder, :kill) end)

    # The test certificate is not issued for 127.0.0.1: check its chain only.
    trusted = [cacerts: certs.client_config[:cacerts], server_name_indication: :disable]

    register = fn ssl ->
      Loom.HTTP.operation(base_url: "https://127.0.0.1:#{port}", allow: [{"GET", "/s"}], ssl: ssl)
    end

    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: %{
           {"https.trusted", "1"} => register.(trusted),
           {"https.default", "1"} => register.(server_name_indication: :disable)
         }},
        id: :tls
      )

    d = new("tls") |> Loom.Workflow.http("call", "https.trusted", method: "GET", path: "/s")

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "t1", "t1", %{}))

    assert_receive {:http, %{target: "/s", headers: %{"host" => host}}, from}, 5_000
    assert host == "127.0.0.1:#{port}"
    send(from, {200, [{"content-type", "application/json"}], ~s({"secure":true})})
    {:ok, done} = Loom.Testing.await_status(i, @context, run, :completed, timeout: 10_000)
    assert step(done, "call").output["body"] == %{"secure" => true}

    # Without the test CA the handshake fails before anything is sent.
    d = new("tls") |> Loom.Workflow.http("call", "https.default", method: "GET", path: "/s")

    {:ok, %{workflow_id: run}} =
      Loom.submit(i, @context, Loom.Workflow.submission(d, "t2", "t2", %{}))

    {:ok, failed} = Loom.Testing.await_status(i, @context, run, :failed, timeout: 10_000)
    assert step(failed, "call").output == %{"error" => "connect_failed"}
    refute_received {:http, _, _}
    _ = c
  end

  test "an https destination checks that the certificate names its host", c do
    named = fn name ->
      ec() ++
        [extensions: [{:Extension, {2, 5, 29, 17}, false, [dNSName: String.to_charlist(name)]}]]
    end

    operations =
      for name <- ["localhost", "other.example"], into: %{} do
        certs =
          :public_key.pkix_test_data(%{
            server_chain: %{root: ec(), intermediates: [], peer: named.(name)},
            client_chain: %{root: ec(), intermediates: [], peer: ec()}
          })

        {port, responder} = Responder.start(self(), certs.server_config)
        on_exit(fn -> Process.exit(responder, :kill) end)

        # Only the private CA is added: the host name check stays Loom's default.
        {{"https." <> name, "1"},
         Loom.HTTP.operation(
           base_url: "https://localhost:#{port}",
           allow: [{"GET", "/s"}],
           ssl: [cacerts: certs.client_config[:cacerts]]
         )}
      end

    i =
      start_supervised!(
        {Loom,
         id: Loom.PostgresTestStorage.id(),
         storage: Loom.PostgresTestStorage.storage(),
         authorization: %{module: Policy, options: %{}},
         operations: operations},
        id: :named_tls
      )

    run = fn destination, id ->
      d = new("named") |> Loom.Workflow.http("call", destination, method: "GET", path: "/s")

      {:ok, %{workflow_id: run}} =
        Loom.submit(i, @context, Loom.Workflow.submission(d, id, id, %{}))

      run
    end

    ok = run.("https.localhost", "n1")
    assert_receive {:http, %{target: "/s"}, from}, 5_000
    send(from, {200, [], "named"})
    {:ok, done} = Loom.Testing.await_status(i, @context, ok, :completed, timeout: 10_000)
    assert step(done, "call").output["body"] == "named"

    # A certificate for another name fails the handshake; nothing is sent.
    wrong = run.("https.other.example", "n2")
    {:ok, failed} = Loom.Testing.await_status(i, @context, wrong, :failed, timeout: 10_000)
    assert step(failed, "call").output == %{"error" => "connect_failed"}
    refute_received {:http, _, _}
    _ = c
  end

  test "destinations are checked when the host registers them", c do
    assert c.billing.effect == :idempotent_mutation
    assert c.mailer.effect == :uncertain_mutation

    assert Loom.HTTP.operation(base_url: "https://x.example", allow: [{"GET", "/a"}]).effect ==
             :read_only

    for bad <- [
          [base_url: "http://x.example", allow: [{"GET", "/a"}]],
          [base_url: "ftp://x.example", allow: [{"GET", "/a"}]],
          [base_url: "https://u:p@x.example", allow: [{"GET", "/a"}]],
          [base_url: "https://x.example?a=1", allow: [{"GET", "/a"}]],
          [base_url: "https://x.example", allow: []],
          [base_url: "https://x.example", allow: [{"GET", "/a/**/b"}]],
          [base_url: "https://x.example", allow: [{"TRACE", "/a"}]],
          [base_url: "https://x.example", allow: [{"GET", "a"}]]
        ],
        do: assert_raise(ArgumentError, fn -> Loom.HTTP.operation(bad) end)

    assert Loom.HTTP.operation(
             base_url: "http://x.example",
             allow_http: true,
             allow: [{"GET", "/a"}]
           ).options.base.origin == "http://x.example"
  end
end
