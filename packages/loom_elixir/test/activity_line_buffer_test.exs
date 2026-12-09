# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Activity.LineBufferTest do
  use ExUnit.Case, async: true
  alias Loom.Activity.LineBuffer, as: Buffer

  test "secrets and UTF-8 split between chunks reach the redactor as one complete line" do
    owner = self()

    buffer =
      Buffer.new(fn line ->
        send(owner, {:line, String.replace(line, "secret", "[REDACTED]")})
        :ok
      end)
      |> Buffer.push("prefix sec")

    refute_receive {:line, _}
    buffer = buffer |> Buffer.push(<<"ret ", 0xE2>>) |> Buffer.push(<<0x82, 0xAC, "\nlast">>)
    assert_receive {:line, "prefix [REDACTED] €"}
    refute_receive {:line, _}
    Buffer.finish(buffer)
    assert_receive {:line, "last"}
  end

  test "oversized lines are discarded in full and buffer memory remains bounded" do
    owner = self()

    buffer =
      Buffer.new(fn line ->
        send(owner, {:line, line})
        :ok
      end)

    buffer =
      Enum.reduce(1..1000, buffer, fn _, buffer ->
        Buffer.push(buffer, String.duplicate("x", 1024))
      end)

    assert byte_size(buffer.tail) == 0
    assert buffer.discarding
    buffer |> Buffer.push("secret tail\nsafe\n") |> Buffer.finish()
    assert_receive {:line, "[output line withheld: exceeds 2048 bytes]"}
    assert_receive {:line, "safe"}
    refute_receive {:line, _}
  end

  test "invalid UTF-8 and callback failures are explicit" do
    assert {:error, %{code: :activity_disabled}} =
             Loom.Activity.emit(%{}, %{
               schema_version: 1,
               kind: :log,
               level: :info,
               text: "disabled"
             })

    owner = self()

    Buffer.new(fn line ->
      send(owner, {:line, line})
      :ok
    end)
    |> Buffer.push(<<255, 10>>)

    assert_receive {:line, "[output line withheld: invalid UTF-8]"}

    buffer =
      Buffer.new(fn _ -> {:error, :forbidden} end)
      |> Buffer.push("first\n")
      |> Buffer.push("second\n")

    assert buffer.error == :forbidden
    assert buffer.tail == ""
  end

  test "structured envelope framing has a separate hard bound and preserves complete records" do
    owner = self()

    callback = fn line ->
      send(owner, {:line, line})
      :ok
    end

    buffer = Buffer.new(callback, max_line_bytes: 65536)
    record = String.duplicate("x", 65536)
    buffer = buffer |> Buffer.push(binary_part(record, 0, 30000))
    refute_receive {:line, _}
    buffer = Buffer.push(buffer, binary_part(record, 30000, 35536) <> "\n")
    assert_receive {:line, ^record}
    buffer = Buffer.push(buffer, record <> "private tail\nnext\n")
    assert buffer.tail == ""
    assert_receive {:line, "[output line withheld: exceeds 65536 bytes]"}
    assert_receive {:line, "next"}

    for limit <- [0, -1, 65537, "2048"] do
      assert_raise MatchError, fn -> Buffer.new(callback, max_line_bytes: limit) end
    end
  end
end
