# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.HTTP.Client do
  @moduledoc false
  # One HTTP/1.1 request per call, on its own connection: no hidden retries or
  # redirects (OTP's httpc resends after a short 503 Retry-After), and a response
  # is read only up to its size limit, within one deadline.

  @doc """
  `{:ok, status, headers, body}`, `{:error, :connect_failed}` when nothing was
  sent, `{:error, :too_large}`, or `{:error, :response_lost}` once the request
  may have arrived.
  """
  def request(
        %{scheme: scheme, host: host, port: port} = target,
        method,
        path,
        headers,
        body,
        options
      ) do
    deadline = System.monotonic_time(:millisecond) + options.timeout_ms
    connect_timeout = min(options.timeout_ms, 5_000)

    case connect(scheme, host, port, connect_timeout, options.ssl) do
      {:ok, transport, socket} ->
        try do
          exchange(transport, socket, target, method, path, headers, body, deadline, options)
        after
          transport.close(socket)
        end

      {:error, _} ->
        {:error, :connect_failed}
    end
  end

  defp connect("http", host, port, timeout, _) do
    case :gen_tcp.connect(address(host), port, [:binary, active: false, packet: :raw], timeout) do
      {:ok, socket} -> {:ok, :gen_tcp, socket}
      error -> error
    end
  end

  defp connect("https", host, port, timeout, ssl) do
    case :ssl.connect(address(host), port, [:binary, active: false, packet: :raw] ++ ssl, timeout) do
      {:ok, socket} -> {:ok, :ssl, socket}
      error -> error
    end
  end

  defp address(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, ip} -> ip
      _ -> String.to_charlist(host)
    end
  end

  defp exchange(transport, socket, target, method, path, headers, body, deadline, options) do
    payload = body || ""

    host =
      if target.default_port?,
        do: target.host_header,
        else: "#{target.host_header}:#{target.port}"

    head =
      [
        {"host", host},
        {"connection", "close"},
        {"user-agent", "loom"}
        | if(body == nil and method in ["GET", "HEAD"],
            do: [],
            else: [{"content-length", Integer.to_string(byte_size(payload))}]
          )
      ] ++ Enum.to_list(headers)

    request = [
      method,
      " ",
      path,
      " HTTP/1.1\r\n",
      Enum.map(head, fn {k, v} -> [k, ": ", v, "\r\n"] end),
      "\r\n",
      payload
    ]

    case transport.send(socket, request) do
      :ok ->
        case response(transport, socket, method, deadline, options.max_response_bytes) do
          {:ok, _, _, _} = ok -> ok
          {:error, :too_large} = error -> error
          _ -> {:error, :response_lost}
        end

      _ ->
        {:error, :response_lost}
    end
  end

  defp response(transport, socket, method, deadline, limit) do
    with :ok <- setopts(transport, socket, packet: :http_bin),
         {:ok, status} <- status(transport, socket, deadline),
         {:ok, headers} <- headers(transport, socket, deadline, []),
         :ok <- setopts(transport, socket, packet: :raw) do
      if status in 100..199 do
        # An informational response precedes the real one.
        response(transport, socket, method, deadline, limit)
      else
        lower = Map.new(headers, fn {k, v} -> {String.downcase(k), v} end)

        result =
          cond do
            method == "HEAD" or status in [204, 304] ->
              {:ok, ""}

            String.downcase(lower["transfer-encoding"] || "") =~ "chunked" ->
              chunked(transport, socket, deadline, limit, [], 0)

            lower["content-length"] ->
              sized(transport, socket, lower["content-length"], deadline, limit)

            true ->
              until_close(transport, socket, deadline, limit, [], 0)
          end

        case result do
          {:ok, body} -> {:ok, status, headers, body}
          error -> error
        end
      end
    end
  end

  defp setopts(:gen_tcp, socket, opts), do: :inet.setopts(socket, opts)
  defp setopts(:ssl, socket, opts), do: :ssl.setopts(socket, opts)

  defp recv(transport, socket, length, deadline) do
    left = deadline - System.monotonic_time(:millisecond)
    if left <= 0, do: {:error, :timeout}, else: transport.recv(socket, length, left)
  end

  defp status(transport, socket, deadline) do
    case recv(transport, socket, 0, deadline) do
      {:ok, {:http_response, _, status, _}} -> {:ok, status}
      _ -> {:error, :bad_response}
    end
  end

  defp headers(transport, socket, deadline, acc) do
    case recv(transport, socket, 0, deadline) do
      {:ok, {:http_header, _, name, _, value}} ->
        headers(transport, socket, deadline, [{header_name(name), value} | acc])

      {:ok, :http_eoh} ->
        {:ok, Enum.reverse(acc)}

      _ ->
        {:error, :bad_response}
    end
  end

  defp header_name(name) when is_atom(name), do: Atom.to_string(name)
  defp header_name(name), do: name

  defp sized(transport, socket, value, deadline, limit) do
    case Integer.parse(value) do
      {0, ""} -> {:ok, ""}
      {n, ""} when n > limit -> {:error, :too_large}
      {n, ""} when n > 0 -> recv(transport, socket, n, deadline)
      _ -> {:error, :bad_response}
    end
  end

  defp until_close(transport, socket, deadline, limit, acc, size) do
    case recv(transport, socket, 0, deadline) do
      {:ok, data} when size + byte_size(data) > limit ->
        {:error, :too_large}

      {:ok, data} ->
        until_close(transport, socket, deadline, limit, [acc, data], size + byte_size(data))

      {:error, :closed} ->
        {:ok, IO.iodata_to_binary(acc)}

      error ->
        error
    end
  end

  defp chunked(transport, socket, deadline, limit, acc, size) do
    with :ok <- setopts(transport, socket, packet: :line),
         {:ok, line} <- recv(transport, socket, 0, deadline),
         :ok <- setopts(transport, socket, packet: :raw),
         [hex | _] <- String.split(String.trim(line), ";"),
         {n, ""} <- Integer.parse(hex, 16) do
      cond do
        n == 0 ->
          {:ok, IO.iodata_to_binary(acc)}

        size + n > limit ->
          {:error, :too_large}

        true ->
          with {:ok, data} <- recv(transport, socket, n, deadline),
               {:ok, "\r\n"} <- recv(transport, socket, 2, deadline) do
            chunked(transport, socket, deadline, limit, [acc, data], size + n)
          else
            _ -> {:error, :bad_response}
          end
      end
    else
      _ -> {:error, :bad_response}
    end
  end
end
