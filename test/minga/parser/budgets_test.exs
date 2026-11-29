defmodule Minga.Parser.BudgetsTest do
  use ExUnit.Case, async: true

  alias Minga.Parser.Budgets
  alias Minga.Parser.Protocol

  describe "new/2" do
    test "start options win over the application setting, which wins over the defaults" do
      assert %Budgets{parse_ms: 2_000, request_ms: 1_000, snippet_ms: 1_000} = Budgets.new([], [])

      configured = [parse_budget_ms: 5_000, snippet_budget_ms: 250]

      assert %Budgets{parse_ms: 300, request_ms: 1_000, snippet_ms: 250} =
               Budgets.new([parse_budget_ms: 300], configured)
    end

    test "0 is allowed and means no limit; anything else that is not milliseconds is refused" do
      assert %Budgets{request_ms: 0} = Budgets.new([request_budget_ms: 0], [])

      for bad <- [-1, 0x1_0000_0000, 1.5, "2000", nil] do
        assert_raise ArgumentError, ~r/parse_budget_ms/, fn ->
          Budgets.new([parse_budget_ms: bad], [])
        end
      end
    end
  end

  describe "limit/2" do
    test "puts set_budget right before the command, or sends the command alone for no limit" do
      command = Protocol.encode_close_buffer(7)
      assert Budgets.limit(1_500, command) == [Protocol.encode_set_budget(1_500), command]
      assert Budgets.limit(0, command) == [command]
    end
  end

  test "describe/1 says a budget in seconds" do
    assert Budgets.describe(2_000) == "2 seconds"
    assert Budgets.describe(1_000) == "1 second"
    assert Budgets.describe(1_500) == "1.5 seconds"
    assert Budgets.describe(300) == "0.3 seconds"
  end
end
