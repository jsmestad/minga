defmodule MingaEditor.UI.Picker.HelpSourceTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.HelpSource

  describe "candidates/1" do
    test "builds sorted module and function candidates from supplied exports" do
      labels =
        [{String, [upcase: 1]}, {Enum, [map: 2]}]
        |> HelpSource.candidates_from_exports()
        |> Enum.map(& &1.label)

      assert labels == ["Enum", "Enum.map/2", "String", "String.upcase/1"]
    end

    @tag :heavy
    test "discovers public functions and refreshes cached candidates as modules change" do
      module = Module.concat(__MODULE__, "Dynamic#{System.unique_integer([:positive])}")
      label = inspect(module)

      on_exit(fn ->
        :code.delete(module)
        :code.purge(module)
      end)

      labels = candidate_labels()

      assert "Enum" in labels
      assert "Enum.map/2" in labels
      refute label in labels

      Code.compile_quoted(
        quote do
          defmodule unquote(module) do
            @moduledoc false
            @spec hello() :: :ok
            def hello, do: :ok
          end
        end
      )

      loaded_labels = candidate_labels()
      assert "#{label}.hello/0" in loaded_labels
      refute "#{label}.after_reload/0" in loaded_labels

      :code.delete(module)
      :code.purge(module)

      Code.compile_quoted(
        quote do
          defmodule unquote(module) do
            @moduledoc false
            @spec after_reload() :: :ok
            def after_reload, do: :ok

            @spec hello() :: :ok
            def hello, do: :ok
          end
        end
      )

      labels = candidate_labels()
      assert "#{label}.after_reload/0" in labels
      assert "#{label}.hello/0" in labels
    end
  end

  @spec candidate_labels() :: [String.t()]
  defp candidate_labels do
    minimal_context()
    |> HelpSource.candidates()
    |> Enum.map(& &1.label)
  end

  @spec minimal_context() :: Context.t()
  defp minimal_context do
    struct!(Context,
      buffers: nil,
      editing: nil,
      search: nil,
      viewport: nil,
      tab_bar: nil,
      picker_ui: %{},
      capabilities: %{},
      theme: nil
    )
  end
end
