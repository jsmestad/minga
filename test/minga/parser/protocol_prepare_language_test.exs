defmodule Minga.Parser.ProtocolPrepareLanguageTest do
  use ExUnit.Case, async: true

  alias Minga.Parser.Protocol
  alias Minga.Protocol.Opcodes

  test "prepare_language carries the language name with a u16 length" do
    assert Protocol.encode_prepare_language("elixir") ==
             <<Opcodes.prepare_language(), 6::16, "elixir">>
  end

  test "a name longer than its u16 length is rejected, not truncated" do
    assert_raise FunctionClauseError, fn ->
      Protocol.encode_prepare_language(String.duplicate("x", 65_536))
    end
  end
end
