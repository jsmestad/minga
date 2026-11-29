defmodule Minga.Parser.ProtocolOnRequestTest do
  @moduledoc """
  Wire format of the parser requests that answer text-object targets and document symbols (#4477).
  """

  use ExUnit.Case, async: true

  alias Minga.Language.Symbol
  alias Minga.Parser.Protocol
  alias Minga.Protocol.Opcodes

  describe "encode_request_textobject_target/7" do
    test "carries the position, the kind id, the direction and the count" do
      for {kind, kind_id} <- [function: 0, class: 1, parameter: 2, block: 3, comment: 4, test: 5],
          {direction, direction_id} <- [next: 0, prev: 1] do
        assert Protocol.encode_request_textobject_target(7, 42, 3, 11, kind, direction, 4) ==
                 <<Opcodes.request_textobject_target(), 7::32, 42::32, 3::32, 11::32, kind_id::8,
                   direction_id::8, 4::16>>
      end
    end

    test "rejects a count the wire cannot carry" do
      for count <- [0, 0x10000] do
        assert_raise FunctionClauseError, fn ->
          Protocol.encode_request_textobject_target(7, 42, 0, 0, :function, :next, count)
        end
      end
    end
  end

  test "encode_request_document_symbols/2 carries the buffer and request ids" do
    assert Protocol.encode_request_document_symbols(7, 42) ==
             <<Opcodes.request_document_symbols(), 7::32, 42::32>>
  end

  describe "decode_event/1 for textobject_target_result" do
    test "decodes a target and the absence of one" do
      op = Opcodes.textobject_target_result()

      assert Protocol.decode_event(<<op, 42::32, 1, 3::32, 9::32>>) ==
               {:ok, {:textobject_target_result, 42, {3, 9}}}

      assert Protocol.decode_event(<<op, 42::32, 0>>) ==
               {:ok, {:textobject_target_result, 42, nil}}
    end

    test "does not decode a truncated target" do
      assert Protocol.decode_event(<<Opcodes.textobject_target_result(), 42::32, 1, 3::32>>) ==
               :unknown
    end
  end

  describe "decode_event/1 for document_symbols_result" do
    test "decodes no symbols" do
      assert Protocol.decode_event(<<Opcodes.document_symbols_result(), 42::32, 0::32>>) ==
               {:ok, {:document_symbols_result, 42, []}}
    end

    test "decodes symbol entries with their kinds" do
      entries =
        [
          {0, "run", {1, 2, 4, 5}},
          {1, "App", {0, 0, 10, 3}},
          {2, "call", {6, 2, 8, 5}},
          {3, "Behaviour", {12, 0, 20, 3}},
          {4, "renders", {22, 2, 24, 5}}
        ]
        |> Enum.map_join(&encode_symbol/1)

      payload = <<Opcodes.document_symbols_result(), 42::32, 5::32, entries::binary>>

      assert Protocol.decode_event(payload) ==
               {:ok,
                {:document_symbols_result, 42,
                 [
                   %Symbol{kind: :function, name: "run", range: {1, 2, 4, 5}},
                   %Symbol{kind: :module, name: "App", range: {0, 0, 10, 3}},
                   %Symbol{kind: :method, name: "call", range: {6, 2, 8, 5}},
                   %Symbol{kind: :interface, name: "Behaviour", range: {12, 0, 20, 3}},
                   %Symbol{kind: :test, name: "renders", range: {22, 2, 24, 5}}
                 ]}}
    end

    test "a short or overlong entry list is malformed" do
      entry = encode_symbol({0, "run", {1, 2, 4, 5}})
      op = Opcodes.document_symbols_result()

      assert Protocol.decode_event(<<op, 42::32, 2::32, entry::binary>>) == {:error, :malformed}

      assert Protocol.decode_event(<<op, 42::32, 1::32, entry::binary, 0>>) ==
               {:error, :malformed}
    end
  end

  @spec encode_symbol({non_neg_integer(), String.t(), Symbol.range()}) :: binary()
  defp encode_symbol({kind, name, {start_row, start_col, end_row, end_col}}) do
    <<kind::8, byte_size(name)::16, name::binary, start_row::32, start_col::32, end_row::32,
      end_col::32>>
  end
end
