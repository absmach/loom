# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.HTTP do
  @moduledoc """
  A built-in operation that makes one HTTP request to a destination the host
  allows, as a durable workflow step.

  The host registers each destination as an operation; the workflow names it and
  says which request to make. The destination's base URL, the methods and paths
  it may call, and its credentials stay in host configuration: a definition (or
  an agent writing one) can reach nothing else, and secrets are added when the
  request is sent, never stored in the run.

      operations: %{
        {"http.billing", "1"} =>
          Loom.HTTP.operation(
            base_url: "https://billing.example.com",
            allow: [{"POST", "/v1/charges"}, {"GET", "/v1/charges/*"}],
            headers: %{"authorization" => {:env, "BILLING_TOKEN", "Bearer "}},
            idempotency_header: "Idempotency-Key"
          )
      }

      Loom.Workflow.http(d, "charge", "http.billing",
        method: "POST", path: "/v1/charges",
        body: %{"currency" => "EUR"},
        from: %{"body.amount" => ["dependencies", "quote", "amount"]},
        retry: %{max_attempts: 5, initial_delay_ms: 1000})

  ## Destination options

    * `:base_url` (required): `https://host[:port][/prefix]`. Plain `http` only
      for loopback hosts, or with `allow_http: true`.
    * `:allow` (required): `{method, path}` pairs. A path segment `*` matches one
      segment and a final `**` the rest, so `{"GET", "/v1/charges/*"}` allows
      `GET /v1/charges/ch_1`.
    * `:headers`: header name to a value, `{:env, "VAR"}`, `{:env, "VAR", prefix}`
      or a zero-arity function, read for every request. A step cannot replace them.
    * `:idempotency_header`: sends the step's idempotency key in this header on
      every request but `GET`/`HEAD`. The key is the same on every attempt of the
      step (`"loom_"` and 40 hex characters), so a provider that deduplicates by it
      performs a retried request once.
    * `:effect`: the registration's effect. Default: `:read_only` when only `GET`
      and `HEAD` are allowed, `:idempotent_mutation` with an `:idempotency_header`,
      and `:uncertain_mutation` otherwise.
    * `:timeout_ms` (default 10,000), `:max_response_bytes` (default 65,536),
      `:response_headers` (lowercase names copied into the output; default
      `["content-type", "location", "etag", "retry-after"]`), `:ssl` (extra TLS
      options, such as `cacertfile:`).

  Other registry keys (`rate_limit:`, `circuit_breaker:`, `lease_ms:`, ...) can be
  merged into the returned entry.

  ## Step input

  `method`, `path` (with `{name}` placeholders), and optional `params` (placeholder
  values), `query` (map), `headers` (map), `body` (JSON, sent as
  `application/json`) or `form` (map, sent form-encoded), `accept` (extra statuses
  that complete the step, such as `[404]`) and `from`: targets `"body.k"`,
  `"form.k"`, `"query.k"`, `"params.k"` or `"headers.k"` to paths into the step's
  input (`["workflow", ...]`, `["dependencies", step, ...]`, `["step", ...]`).

  ## Outcome

  A 2xx (or accepted) status completes the step with `%{"status", "headers",
  "body"}`; a JSON response body is decoded, text kept, other content returned as
  `"body_base64"`. Other statuses fail it with the same output. 408, 425, 429 and
  5xx failures, and connections that failed before sending, are retryable (by the
  step's `retry` policy), after any `Retry-After` in seconds. Redirects are not
  followed. A request whose response was lost (a timeout or closed connection)
  is retryable when the effect is `:read_only` or `:idempotent_mutation`; under
  `:uncertain_mutation` it, and a 500, 502 or 504, is reported uncertain, so the
  run waits for a person instead of sending it twice; inspection
  (`Loom.reconcile/3`) of an attempt whose result was lost follows the same rule.
  A response over
  `:max_response_bytes` fails the step for good, or is uncertain under
  `:uncertain_mutation`. Each attempt sends exactly one request. A request the
  destination does not allow, or an invalid step input, fails without being sent.
  """
  @behaviour Loom.Operation

  @retry_statuses [408, 425, 429, 500, 502, 503, 504]
  @unknown_statuses [500, 502, 504]
  @reserved_headers ~w(host content-length connection transfer-encoding upgrade te trailer keep-alive proxy-authorization)

  @doc "A registry entry for one destination; see the module documentation for options."
  def operation(options) do
    options = Map.new(options)
    base = parse_base!(Map.fetch!(options, :base_url), Map.get(options, :allow_http, false))
    allow = Enum.map(Map.fetch!(options, :allow), &rule!/1)
    if allow == [], do: raise(ArgumentError, "allow must list at least one {method, path}")

    effect =
      Map.get_lazy(options, :effect, fn ->
        cond do
          Enum.all?(allow, fn {m, _} -> m in ["GET", "HEAD"] end) -> :read_only
          Map.has_key?(options, :idempotency_header) -> :idempotent_mutation
          true -> :uncertain_mutation
        end
      end)

    headers =
      Map.new(Map.get(options, :headers, %{}), fn {k, v} -> {String.downcase(k), v} end)

    %{
      module: __MODULE__,
      effect: effect,
      options: %{
        base: base,
        allow: allow,
        headers: headers,
        idempotency_header: Map.get(options, :idempotency_header),
        effect: effect,
        timeout_ms: Map.get(options, :timeout_ms, 10_000),
        max_response_bytes: Map.get(options, :max_response_bytes, 65_536),
        response_headers:
          Map.get(options, :response_headers, ~w(content-type location etag retry-after)),
        ssl: Map.get(options, :ssl, [])
      }
    }
  end

  @impl true
  def execute(envelope, options) do
    case request(envelope, options) do
      {:ok, request} -> send_request(envelope, request, options)
      {:error, reason} -> refuse(envelope, reason)
    end
  end

  @doc """
  Inspection of an attempt whose result was lost (`Loom.reconcile/3`), by the
  same rule as a lost response: a request to a `:read_only` or
  `:idempotent_mutation` destination is safe to send again; under
  `:uncertain_mutation` it may have been performed, so it stays uncertain for an
  operator to resolve.
  """
  @impl true
  def inspect(envelope, options) do
    if options.effect in [:read_only, :idempotent_mutation],
      do:
        Loom.Operation.result(envelope, :safely_retryable, %{}, receipt_ref: "loom:http:resend"),
      else: Loom.Operation.result(envelope, :uncertain, %{})
  end

  @doc """
  The step's idempotency key: the same on every attempt of one step of one run,
  and different in another run (including a rewind or replay of it).
  """
  def idempotency_key(%{workflow_id: workflow, task_id: task}) do
    hash = :crypto.hash(:sha256, :erlang.term_to_binary({workflow, task}))
    "loom_" <> binary_part(Base.encode16(hash, case: :lower), 0, 40)
  end

  # --- Building the request -------------------------------------------------

  defp request(envelope, options) do
    input = envelope.input
    step = input["step"] || %{}

    with {:ok, step} <- apply_from(step, input),
         {:ok, method} <- method(step["method"]),
         {:ok, path} <- path(step["path"], step["params"] || %{}),
         :ok <- allowed(options.allow, method, path),
         {:ok, query} <- string_map(step["query"] || %{}, :invalid_query),
         {:ok, step_headers} <- step_headers(step["headers"] || %{}, options),
         {:ok, accept} <- accept(step["accept"] || []),
         {:ok, body, type} <- body(step),
         {:ok, secret_headers} <- secret_headers(options.headers) do
      key = idempotency_key(envelope)

      idempotency =
        if options.idempotency_header && method not in ["GET", "HEAD"],
          do: [{String.downcase(options.idempotency_header), key}],
          else: []

      headers =
        Map.merge(step_headers, Map.new(secret_headers ++ idempotency))
        |> then(&if(type, do: Map.put_new(&1, "content-type", type), else: &1))

      {:ok,
       %{
         method: method,
         target: target(options.base, path, query),
         headers: headers,
         body: body,
         accept: accept
       }}
    end
  end

  # `from` copies values out of the step's own input into one-level targets.
  defp apply_from(step, input) do
    case Map.get(step, "from", %{}) do
      from when is_map(from) ->
        Enum.reduce_while(from, {:ok, Map.delete(step, "from")}, fn {target, path}, {:ok, acc} ->
          with [field, key] when field in ~w(body form query params headers) <-
                 String.split(target, ".", parts: 2),
               true <- is_list(path),
               {:ok, value} <- fetch(input, path),
               container when is_map(container) <- Map.get(acc, field, %{}) do
            {:cont, {:ok, Map.put(acc, field, Map.put(container, key, value))}}
          else
            {:error, _} = error -> {:halt, error}
            _ -> {:halt, {:error, {:invalid_from, target}}}
          end
        end)

      _ ->
        {:error, {:invalid_from, nil}}
    end
  end

  defp fetch(value, []), do: {:ok, value}

  defp fetch(map, [key | rest]) when is_map(map) and is_binary(key) do
    case Map.fetch(map, key) do
      {:ok, value} -> fetch(value, rest)
      :error -> {:error, {:missing_value, key}}
    end
  end

  defp fetch(list, [index | rest]) when is_list(list) and is_integer(index) and index >= 0 do
    case Enum.fetch(list, index) do
      {:ok, value} -> fetch(value, rest)
      :error -> {:error, {:missing_value, index}}
    end
  end

  defp fetch(_, [key | _]), do: {:error, {:missing_value, key}}

  @methods ~w(GET HEAD POST PUT PATCH DELETE)
  defp method(m) when is_binary(m) do
    upper = String.upcase(m)
    if upper in @methods, do: {:ok, upper}, else: {:error, :invalid_method}
  end

  defp method(_), do: {:error, :invalid_method}

  # A path is "/"-separated segments; placeholders are filled with encoded values.
  defp path("/" <> _ = path, params) when byte_size(path) <= 2048 and is_map(params) do
    segments = String.split(String.trim_leading(path, "/"), "/")

    Enum.reduce_while(segments, {:ok, []}, fn segment, {:ok, acc} ->
      case fill(segment, params) do
        {:ok, filled} -> {:cont, {:ok, [filled | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, filled} -> {:ok, Enum.reverse(filled)}
      error -> error
    end
  end

  defp path(_, _), do: {:error, :invalid_path}

  defp fill(segment, params) do
    case Regex.run(~r/\A\{([A-Za-z0-9_]+)\}\z/, segment) do
      [_, name] ->
        case Map.fetch(params, name) do
          {:ok, value} when is_binary(value) or is_integer(value) ->
            text = to_string(value)

            if text in ["", ".", ".."],
              do: {:error, :invalid_path},
              else: {:ok, URI.encode(text, &URI.char_unreserved?/1)}

          _ ->
            {:error, {:missing_value, name}}
        end

      nil ->
        if segment in [".", ".."] or
             not Regex.match?(~r/\A[A-Za-z0-9\-._~!$&'()*+,;=:@%]*\z/, segment),
           do: {:error, :invalid_path},
           else: {:ok, segment}
    end
  end

  defp allowed(rules, method, segments) do
    if Enum.any?(rules, fn {m, pattern} -> m == method and matches?(pattern, segments) end),
      do: :ok,
      else: {:error, :destination_not_allowed}
  end

  defp matches?(["**"], [_ | _]), do: true
  defp matches?([], []), do: true
  defp matches?(["*" | rest], [segment | more]) when segment != "", do: matches?(rest, more)
  defp matches?([same | rest], [same | more]), do: matches?(rest, more)
  defp matches?(_, _), do: false

  defp string_map(map, code) when is_map(map) do
    if Enum.all?(map, fn {k, v} -> is_binary(k) and scalar?(v) end),
      do: {:ok, Map.new(map, fn {k, v} -> {k, to_string(v)} end)},
      else: {:error, code}
  end

  defp string_map(_, code), do: {:error, code}

  defp scalar?(v), do: is_binary(v) or is_number(v) or is_boolean(v)

  defp step_headers(headers, options) do
    with {:ok, map} <- string_map(headers, :invalid_headers) do
      lower = Map.new(map, fn {k, v} -> {String.downcase(k), v} end)
      own = [String.downcase(options.idempotency_header || "") | Map.keys(options.headers)]

      cond do
        Enum.any?(Map.keys(lower), &(&1 in @reserved_headers or &1 in own)) ->
          {:error, :header_not_allowed}

        Enum.any?(lower, fn {k, v} -> not header_name?(k) or not header_text?(v) end) ->
          {:error, :invalid_headers}

        true ->
          {:ok, lower}
      end
    end
  end

  defp header_name?(name), do: Regex.match?(~r/\A[!#$%&'*+\-.^_`|~0-9a-z]+\z/, name)
  defp header_text?(text), do: not String.contains?(text, ["\r", "\n", <<0>>])

  defp accept(list) when is_list(list) do
    if Enum.all?(list, &(is_integer(&1) and &1 in 100..599)),
      do: {:ok, list},
      else: {:error, :invalid_accept}
  end

  defp accept(_), do: {:error, :invalid_accept}

  defp body(%{"body" => _, "form" => _}), do: {:error, :body_and_form}

  defp body(%{"form" => form}) do
    with {:ok, map} <- string_map(form, :invalid_form),
         do: {:ok, URI.encode_query(map), "application/x-www-form-urlencoded"}
  end

  defp body(%{"body" => body}), do: {:ok, encode(body), "application/json"}
  defp body(_), do: {:ok, nil, nil}

  defp secret_headers(headers) do
    Enum.reduce_while(headers, {:ok, []}, fn {name, source}, {:ok, acc} ->
      case secret(source) do
        value when is_binary(value) -> {:cont, {:ok, [{name, value} | acc]}}
        _ -> {:halt, {:error, {:secret_unavailable, name}}}
      end
    end)
  end

  defp secret(value) when is_binary(value), do: value
  defp secret({:env, var}), do: System.get_env(var)

  defp secret({:env, var, prefix}) do
    case System.get_env(var) do
      nil -> nil
      value -> prefix <> value
    end
  end

  defp secret(fun) when is_function(fun, 0), do: fun.()
  defp secret(_), do: nil

  defp target(base, segments, query) do
    path = base.prefix <> "/" <> Enum.join(segments, "/")
    if query == %{}, do: path, else: path <> "?" <> URI.encode_query(query)
  end

  # --- Sending ---------------------------------------------------------------

  defp send_request(envelope, request, options) do
    ssl = if options.base.scheme == "https", do: ssl(options.base.host, options.ssl), else: []

    case Loom.HTTP.Client.request(
           options.base,
           request.method,
           request.target,
           request.headers,
           request.body,
           %{
             timeout_ms: options.timeout_ms,
             ssl: ssl,
             max_response_bytes: options.max_response_bytes
           }
         ) do
      {:ok, status, headers, body} ->
        response(envelope, request, options, status, headers, body)

      {:error, :connect_failed} ->
        failed(envelope, %{"error" => "connect_failed"}, true, nil)

      {:error, :too_large} ->
        # The request was performed but its answer cannot be recorded; sending it
        # again would get the same answer.
        if options.effect == :uncertain_mutation,
          do: Loom.Operation.result(envelope, :uncertain, %{"error" => "response_too_large"}),
          else: failed(envelope, %{"error" => "response_too_large"}, false, nil)

      {:error, :response_lost} ->
        # The request may have arrived; only a deduplicating destination may resend it.
        lost(envelope, options, %{"error" => "response_lost"})
    end
  end

  defp ssl(host, extra) do
    [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      depth: 4,
      server_name_indication: String.to_charlist(host),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]
    |> Keyword.merge(extra)
  end

  defp response(envelope, request, options, status, raw_headers, body) do
    headers =
      for {k, v} <- raw_headers,
          name = String.downcase(to_string(k)),
          name in options.response_headers,
          into: %{},
          do: {name, to_string(v)}

    output = Map.merge(%{"status" => status, "headers" => headers}, decode(headers, body))

    retry_after =
      Enum.find_value(raw_headers, fn {k, v} ->
        if String.downcase(to_string(k)) == "retry-after", do: retry_after(to_string(v))
      end)

    cond do
      status in 200..299 or status in request.accept ->
        Loom.Operation.result(envelope, :completed, output, receipt_ref: receipt(status))

      status in @unknown_statuses and options.effect == :uncertain_mutation ->
        Loom.Operation.result(envelope, :uncertain, output)

      status in @retry_statuses ->
        failed(envelope, output, true, retry_after)

      true ->
        failed(envelope, output, false, nil)
    end
  end

  defp lost(envelope, %{effect: effect}, output)
       when effect in [:read_only, :idempotent_mutation],
       do: failed(envelope, output, true, nil)

  defp lost(envelope, _, output), do: Loom.Operation.result(envelope, :uncertain, output)

  defp failed(envelope, output, retryable, retry_after) do
    options =
      [retryable: retryable] ++ if(retry_after, do: [retry_after_ms: retry_after], else: [])

    Loom.Operation.result(envelope, :failed, output, options)
  end

  defp refuse(envelope, reason) do
    {code, detail} =
      case reason do
        {code, detail} -> {code, detail}
        code -> {code, nil}
      end

    output = %{"error" => Atom.to_string(code)}
    output = if detail, do: Map.put(output, "detail", to_string(detail)), else: output
    failed(envelope, output, false, nil)
  end

  defp receipt(status), do: "http-#{status}"

  defp retry_after(nil), do: nil

  defp retry_after(value) do
    case Integer.parse(String.trim(value)) do
      {seconds, ""} when seconds >= 0 -> min(seconds * 1000, 86_400_000)
      _ -> nil
    end
  end

  defp decode(_, ""), do: %{"body" => :null}

  defp decode(headers, body) do
    type = Map.get(headers, "content-type", "")

    cond do
      String.contains?(type, "json") ->
        try do
          %{"body" => :json.decode(body)}
        rescue
          _ -> text(body)
        end

      true ->
        text(body)
    end
  end

  defp text(body) do
    if String.valid?(body), do: %{"body" => body}, else: %{"body_base64" => Base.encode64(body)}
  end

  defp encode(value), do: value |> :json.encode() |> IO.iodata_to_binary()

  # --- Configuration ---------------------------------------------------------

  defp parse_base!(url, allow_http) do
    uri = URI.parse(url)

    cond do
      uri.scheme not in ["https", "http"] or uri.host in [nil, ""] or uri.query != nil or
        uri.fragment != nil or uri.userinfo != nil ->
        raise ArgumentError, "base_url must be an http(s) URL without query, fragment or user"

      uri.scheme == "http" and not allow_http and
          uri.host not in ["127.0.0.1", "localhost", "::1"] ->
        raise ArgumentError, "plain http needs a loopback host or allow_http: true"

      true ->
        host = if String.contains?(uri.host, ":"), do: "[#{uri.host}]", else: uri.host

        %{
          scheme: uri.scheme,
          host: uri.host,
          port: uri.port,
          host_header: host,
          default_port?: uri.port == URI.default_port(uri.scheme),
          origin:
            "#{uri.scheme}://#{host}" <>
              if(uri.port == URI.default_port(uri.scheme), do: "", else: ":#{uri.port}"),
          prefix: String.trim_trailing(uri.path || "", "/")
        }
    end
  end

  defp rule!({method, "/" <> _ = path}) when is_binary(method) do
    upper = String.upcase(method)
    unless upper in @methods, do: raise(ArgumentError, "unsupported method #{method}")
    segments = String.split(String.trim_leading(path, "/"), "/")

    if Enum.drop(segments, -1) |> Enum.member?("**"),
      do: raise(ArgumentError, "** may only end a path pattern: #{path}")

    {upper, segments}
  end

  defp rule!(other),
    do: raise(ArgumentError, "allow entries are {method, \"/path\"}: #{inspect(other)}")
end
