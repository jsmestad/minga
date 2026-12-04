defmodule Minga.RenderModel.UI.StatusBarTest do
  use ExUnit.Case, async: true

  alias Minga.RenderModel.UI.StatusBar
  alias Minga.RenderModel.UI.StatusBar.Data

  describe "%StatusBar{}" do
    test "requires semantic content kind and data" do
      model = %StatusBar{content_kind: :buffer, data: %Data{mode: :normal}}

      assert model.content_kind == :buffer
      assert model.data.mode == :normal
    end

    test "raises when required fields are missing" do
      assert_raise ArgumentError, fn ->
        struct!(StatusBar, %{})
      end
    end
  end
end
