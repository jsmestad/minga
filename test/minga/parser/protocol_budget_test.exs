defmodule Minga.Parser.ProtocolBudgetTest do
  use ExUnit.Case, async: true

  alias Minga.Parser.Protocol
  alias Minga.Protocol.Opcodes

  test "set_budget carries the milliseconds as a u32" do
    assert Protocol.encode_set_budget(2_000) == <<Opcodes.set_budget(), 2_000::32>>
    assert Protocol.encode_set_budget(0) == <<Opcodes.set_budget(), 0::32>>
  end

  test "budget_exceeded names a parse by its version and a request by its request ID" do
    assert Protocol.decode_event(<<Opcodes.budget_exceeded(), 0, 7::32, 3::32>>) ==
             {:ok, {:budget_exceeded, :parse, 7, 3}}

    assert Protocol.decode_event(<<Opcodes.budget_exceeded(), 1, 7::32, 42::32>>) ==
             {:ok, {:budget_exceeded, :request, 7, 42}}
  end

  test "a budget_exceeded with an unknown subject or the wrong length is not decoded" do
    assert Protocol.decode_event(<<Opcodes.budget_exceeded(), 2, 7::32, 3::32>>) == :unknown
    assert Protocol.decode_event(<<Opcodes.budget_exceeded(), 0, 7::32>>) == :unknown
  end
end
