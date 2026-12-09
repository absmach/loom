# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule RemoteHost.Wire do
  @moduledoc "Authenticated, bounded loopback example protocol; no encryption or public network listener."
  @max_frame 131_072

  def encode(value, secret) when byte_size(secret) == 32 do
    body = :erlang.term_to_binary(value, [:deterministic])
    if byte_size(body) + 32 > @max_frame, do: raise(ArgumentError, "frame too large")
    :crypto.mac(:hmac, :sha256, secret, body) <> body
  end

  def decode(<<mac::binary-size(32), body::binary>>, secret)
      when byte_size(secret) == 32 and byte_size(body) <= @max_frame - 32 do
    # Compressed external terms can expand beyond the wire limit. Authenticate
    # before decoding; safe decoding also prevents atom creation.
    with false <- match?(<<131, 80, _::binary>>, body),
         true <- :crypto.hash_equals(mac, :crypto.mac(:hmac, :sha256, secret, body)) do
      {:ok, :erlang.binary_to_term(body, [:safe])}
    else
      _ -> {:error, :invalid_frame}
    end
  rescue
    _ -> {:error, :invalid_frame}
  end

  def decode(_, _), do: {:error, :invalid_frame}

  def request(config, action, envelope) do
    nonce = :crypto.strong_rand_bytes(16)
    frame = encode({:request, 1, config.receiver_id, nonce, action, envelope}, config.secret)
    digest = :crypto.hash(:sha256, frame)

    with {:ok, socket} <- :gen_tcp.connect({127, 0, 0, 1}, config.port, options(), 1_000) do
      try do
        with :ok <- :gen_tcp.send(socket, frame),
             {:ok, reply} <- :gen_tcp.recv(socket, 0, 1_000),
             {:ok, {:response, 1, receiver, ^nonce, ^action, ^digest, result}} <-
               decode(reply, config.secret),
             true <- receiver == config.receiver_id do
          result
        else
          _ -> {:error, :unverified_response}
        end
      after
        :gen_tcp.close(socket)
      end
    end
  rescue
    _ -> {:error, :transport_unavailable}
  end

  def options,
    do: [
      :binary,
      packet: 4,
      packet_size: @max_frame,
      active: false,
      send_timeout: 1_000,
      send_timeout_close: true
    ]
end
