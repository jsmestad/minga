defmodule MingaEditor.UI.Picker.HelpSourceTest do
  @moduledoc false
  # The code-server test starts an isolated BEAM with its own application registry.
  use ExUnit.Case, async: false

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
    @tag timeout: 30_000
    test "discovers public functions and refreshes cached candidates as modules change" do
      code = ~S'''
      import ExUnit.Assertions
      alias MingaEditor.UI.Picker.Context
      alias MingaEditor.UI.Picker.HelpSource

      context =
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

      labels = fn -> context |> HelpSource.candidates() |> Enum.map(& &1.label) end

      # One declared module exercises app discovery without loading the entire editor.
      :ok = :application.load({:application, :minga, [modules: [Minga.Buffer.EditSource]]})
      assert :code.is_loaded(Minga.Buffer.EditSource) == false
      initial = labels.()
      assert "Minga.Buffer.EditSource.user/0" in initial
      assert "Enum" in initial
      assert "Enum.map/2" in initial
      refute "Minga.Test.DynamicHelpCandidate" in initial

      defmodule Minga.Test.DynamicHelpCandidate do
        def hello, do: :ok
      end

      loaded = labels.()
      assert "Minga.Test.DynamicHelpCandidate.hello/0" in loaded
      refute "Minga.Test.DynamicHelpCandidate.after_reload/0" in loaded

      :code.delete(Minga.Test.DynamicHelpCandidate)
      :code.purge(Minga.Test.DynamicHelpCandidate)

      defmodule Minga.Test.DynamicHelpCandidate do
        def after_reload, do: :ok
        def hello, do: :ok
      end

      reloaded = labels.()
      assert "Minga.Test.DynamicHelpCandidate.after_reload/0" in reloaded
      assert "Minga.Test.DynamicHelpCandidate.hello/0" in reloaded
      '''

      ebin = HelpSource |> :code.which() |> List.to_string() |> Path.dirname()

      {output, status} =
        System.cmd("elixir", ["--erl", "+S 1:1", "-pa", ebin, "-e", code], stderr_to_stdout: true)

      assert status == 0, output
    end
  end
end
