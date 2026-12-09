# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

defmodule Loom.Code.Receipt do
  @moduledoc false
  # The signer is available only to trusted application operations. Bind the
  # entire envelope, outcome and output; a receipt from another attempt cannot pass.
  def sign(envelope, result, key) do
    bytes = :erlang.term_to_binary({envelope, Map.delete(result, :receipt_ref)}, [:deterministic])
    :crypto.mac(:hmac, :sha256, key, bytes) |> Base.encode16(case: :lower)
  end

  def valid?(envelope, %{receipt_ref: receipt} = result, key) when is_binary(receipt) do
    expected = sign(envelope, result, key)
    byte_size(receipt) == byte_size(expected) and :crypto.hash_equals(receipt, expected)
  end

  def valid?(_, _, _), do: false
end
