defmodule Minga.Buffer.EditSourceTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.EditSource

  describe "constructors" do
    test "user/0 returns :user" do
      assert EditSource.user() == :user
    end

    test "agent/2 returns tagged tuple with validated args" do
      result = EditSource.agent(self(), "call_123")
      assert {:agent, pid, "call_123"} = result
      assert pid == self()
    end

    test "lsp/1 returns tagged tuple with server name" do
      assert EditSource.lsp(:elixir_ls) == {:lsp, :elixir_ls}
    end

    test "formatter/0 returns :formatter" do
      assert EditSource.formatter() == :formatter
    end

    test "save_transform/0 returns :save_transform" do
      assert EditSource.save_transform() == :save_transform
    end

    test "unknown/0 returns :unknown" do
      assert EditSource.unknown() == :unknown
    end

    test "agent/2 rejects non-pid session_id" do
      assert_raise FunctionClauseError, fn ->
        EditSource.agent(dynamic_term("not-a-pid"), "call")
      end
    end

    test "agent/2 rejects non-binary tool_call_id" do
      assert_raise FunctionClauseError, fn ->
        EditSource.agent(self(), dynamic_term(:not_binary))
      end
    end

    test "lsp/1 rejects non-atom server_name" do
      assert_raise FunctionClauseError, fn -> EditSource.lsp(dynamic_term("elixir_ls")) end
    end
  end

  describe "to_undo_source/1" do
    test "maps :user to :user" do
      assert EditSource.to_undo_source(EditSource.user()) == :user
    end

    test "maps {:agent, pid, tool_call_id} to :agent" do
      assert EditSource.to_undo_source(EditSource.agent(self(), "call_123")) == :agent
    end

    test "maps {:lsp, server_name} to :lsp" do
      assert EditSource.to_undo_source(EditSource.lsp(:elixir_ls)) == :lsp
    end

    test "keeps :formatter and :save_transform, so a reject can tell them from your typing" do
      assert EditSource.to_undo_source(EditSource.formatter()) == :formatter
      assert EditSource.to_undo_source(EditSource.save_transform()) == :save_transform
    end

    test "maps :unknown to :user" do
      assert EditSource.to_undo_source(EditSource.unknown()) == :user
    end

    test "keeps a Minga author key, so its task and step reach the undo history" do
      key = EditSource.minga("task-1", "call-1")

      assert key == {:minga, "task-1", "call-1"}
      assert EditSource.to_undo_source(key) == key
    end
  end

  describe "from_undo_source/1" do
    test "maps :user to :user" do
      assert EditSource.from_undo_source(:user) == EditSource.user()
    end

    test "maps :agent to {:agent, self(), \"unknown\"}" do
      result = EditSource.from_undo_source(:agent)
      assert {:agent, pid, "unknown"} = result
      assert is_pid(pid)
    end

    test "maps :lsp to {:lsp, :unknown}" do
      assert EditSource.from_undo_source(:lsp) == EditSource.lsp(:unknown)
    end

    test "maps :formatter and :save_transform to themselves" do
      assert EditSource.from_undo_source(:formatter) == EditSource.formatter()
      assert EditSource.from_undo_source(:save_transform) == EditSource.save_transform()
    end

    test "maps :recovery to :unknown" do
      assert EditSource.from_undo_source(:recovery) == EditSource.unknown()
    end

    test "keeps a Minga author key" do
      key = EditSource.minga("task-1", "call-1")
      assert EditSource.from_undo_source(key) == key
    end
  end

  @spec dynamic_term(term()) :: term()
  defp dynamic_term(value), do: value
end
