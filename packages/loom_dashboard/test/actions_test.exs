defmodule Loom.Dashboard.ActionsTest do
  use ExUnit.Case, async: true
  alias Loom.Dashboard.Actions

  defmodule ReadOnlyHost do
    def resolve(_), do: {:error, :forbidden}
  end

  defmodule BrokenReceiptHost do
    def authorize_action(_, _, _), do: raise("receipt service failed")
  end

  defmodule UnexpectedReceiptHost do
    def authorize_action(_, _, _), do: :allow
  end

  test "existing read-only resolvers do not implicitly gain operator actions" do
    Code.ensure_loaded!(ReadOnlyHost)

    assert Actions.available(ReadOnlyHost, %{}, %{status: :waiting_for_approval}, %{
             status: :waiting_gate
           }) == []
  end

  test "receipt errors and non-receipt approvals fail closed" do
    pending = %{action: :approve, prepared: nil, command: %{command_id: "decision"}}
    assert {:error, %{code: :forbidden}} = Actions.prepare(BrokenReceiptHost, %{}, pending, nil)

    assert {:error, %{code: :forbidden}} =
             Actions.prepare(UnexpectedReceiptHost, %{}, pending, nil)
  end

  test "a lost-ack retry retains the exact prepared command, reason and receipt" do
    command = %{command_id: "decision", reason: "original", receipt_ref: "original-receipt"}
    pending = %{prepared: command}
    # The receipt issuer must not issue a different command on network uncertainty.
    assert {:ok, ^command} = Actions.prepare(BrokenReceiptHost, %{}, pending, "edited reason")
  end
end
