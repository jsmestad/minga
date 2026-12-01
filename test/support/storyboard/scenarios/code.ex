defmodule Minga.Test.Storyboard.Scenarios.Code do
  @moduledoc "Registry entries for the `code` journey: diagnostics, hover, code actions and references."

  import ExUnit.Assertions
  import Minga.Test.Storyboard.Assertions

  alias Minga.Diagnostics.Diagnostic
  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Scenarios.Edit

  @hover_doc """
  ```elixir
  greet(name :: String.t()) :: String.t()
  ```

  Returns a greeting for the given name.

  The name is preserved exactly, including whitespace and punctuation. The return value is a string, not terminal output.

  ## Examples

  ```elixir
  greet("Maya")
  #=> "Hello, Maya"
  ```

  A caller can use the same function for dialog labels, notifications and logs. It does not read the active project or modify the editor.

  See the [String reference](https://hexdocs.pm/elixir/String.html) for character and encoding examples.
  """

  @diagnostic "Unused argument name"
  @diagnostic_error "Undefined function fetch/1"
  @diagnostic_warning "Unused variable size"
  @diagnostic_content """
  defmodule Example do
    def load do
      name = fetch(:missing)
      size = 1
      name
    end
  end
  """

  @doc "Every `code` entry."
  @spec entries() :: [Entry.t()]
  def entries do
    [
      Entry.built("code.diagnostics.in_file",
        start: [
          content: @diagnostic_content,
          diagnostics: [
            diagnostic(:error, 2, {11, 16}, @diagnostic_error),
            diagnostic(:warning, 3, {4, 8}, @diagnostic_warning)
          ]
        ],
        reach: "] e",
        recognize: &in_file_diagnostics?/1,
        checks: [
          Check.new("the diagnostic key lands on the error without a duplicate echo", fn model ->
            assert in_file_diagnostics?(model)
            refute (model.echo || "") =~ @diagnostic_error
            model
          end)
        ]
      ),
      Entry.built("code.hover",
        start: [content: "greet(name)\n", hover_source: [markdown: @hover_doc]],
        reach: "K",
        recognize: fn model ->
          Enum.any?(hover_lines(model, false), &String.contains?(&1, "Returns a greeting")) and
            not diagnostic_hover?(model)
        end,
        checks: [
          Check.new(
            "the compact hover previews the signature and one paragraph",
            &compact_hover/1
          )
        ]
      ),
      Entry.built("code.diagnostics.hover",
        start: [
          content: "greet(name)\n",
          diagnostics: [diagnostic(:warning, 0, {0, 5}, @diagnostic)],
          hover_source: [markdown: @hover_doc]
        ],
        reach: "K",
        recognize: &diagnostic_hover?/1,
        checks: [
          Check.new(
            "the diagnostic precedes signature and docs, with one Act menu",
            &diagnostic_hover/1
          )
        ]
      ),
      Entry.built("code.diagnostics.list",
        start: [
          content: @diagnostic_content,
          diagnostics: [
            diagnostic(:error, 2, {11, 16}, @diagnostic_error),
            diagnostic(:warning, 3, {4, 8}, @diagnostic_warning)
          ]
        ],
        reach: "SPC c x",
        recognize: &diagnostics_listing?/1,
        checks: [
          Check.new("both source diagnostics appear in the focused drawer", fn model ->
            drawer = model.ui.diagnostics_drawer
            assert drawer.focused?

            assert {
                     {selected, {2, 11}, :error, @diagnostic_error, _},
                     {_, {3, 4}, :warning, @diagnostic_warning, _}
                   } = drawer.rows

            assert drawer.selected == selected
          end)
        ]
      ),
      Entry.built("code.diagnostics.none",
        reach: "1 SPC c x",
        recognize: &empty_diagnostics_drawer?/1,
        checks: [
          Check.new("an empty list says so and points somewhere", fn model ->
            empty = model.ui.diagnostics_drawer.empty
            assert empty.title == "No problems in this file."
            assert empty.why == "No language server checks this file."

            assert Enum.map(empty.actions, &{&1.key, &1.label}) == [
                     {"", "Install a language server"},
                     {"", "Show what ran"}
                   ]
          end)
        ]
      ),
      Entry.built("code.actions.none",
        reach: "1 SPC c a",
        recognize: &(is_binary(&1.echo) and &1.echo =~ ~r/^No code actions/),
        checks: [
          Check.new(
            "the echo line answers and names the next step, and nothing opens",
            fn model ->
              model
              |> assert_notice("No code actions at 1:1 (no language server)", [
                {"SPC a ?", "ask Minga"}
              ])
              |> assert_resting()
            end
          )
        ]
      ),
      Entry.built("code.references.none",
        reach: "1 SPC c D",
        recognize: &(is_binary(&1.echo) and &1.echo =~ ~r/^No references/),
        checks: [
          Check.new(
            "the echo line answers and names the next step, and nothing opens",
            fn model ->
              model
              |> assert_notice("No references to defmodule (no server)", [
                {"SPC s p", "search the project"}
              ])
              |> assert_resting()
            end
          )
        ]
      ),
      Entry.built("code.hover.focused",
        start: [content: "greet(name)\n", hover_source: [markdown: @hover_doc]],
        reach: "K K",
        recognize: &focused_hover?/1,
        checks: [
          Check.new(
            "the focused hover opens on the signature and retains the action hint",
            &focused_hover/1
          )
        ]
      )
    ]
  end

  @spec diagnostics_listing?(Model.t()) :: boolean()
  defp diagnostics_listing?(%Model{ui: %{diagnostics_drawer: %{offer: offer, rows: rows}}}),
    do: offer > 0 and tuple_size(rows) > 0

  defp diagnostics_listing?(_model), do: false

  @spec empty_diagnostics_drawer?(Model.t()) :: boolean()
  defp empty_diagnostics_drawer?(%Model{
         ui: %{diagnostics_drawer: %{offer: offer, empty: empty}}
       }),
       do: offer > 0 and empty != nil

  defp empty_diagnostics_drawer?(_model), do: false

  @spec diagnostic(
          Diagnostic.severity(),
          non_neg_integer(),
          {non_neg_integer(), non_neg_integer()},
          String.t()
        ) :: Diagnostic.t()
  defp diagnostic(severity, line, {first, last}, message) do
    %Diagnostic{
      range: %{start_line: line, start_col: first, end_line: line, end_col: last},
      severity: severity,
      source: "Expert",
      message: message
    }
  end

  @spec in_file_diagnostics?(Model.t()) :: boolean()
  defp in_file_diagnostics?(
         %Model{
           ui: %{
             status_bar: %{
               data: %{cursor: %{line: line}, diagnostics: %{counts: {1, 1, 0, 0}}}
             }
           }
         } = model
       )
       when line in [2, 3],
       do: Edit.home?(model)

  defp in_file_diagnostics?(_model), do: false

  @spec compact_hover(Model.t()) :: Model.t()
  defp compact_hover(model) do
    assert [heading, signature, _fence, "", "Returns a greeting for the given name."] =
             hover_lines(model, false)

    assert heading =~ "elixir"
    assert signature =~ "greet(name :: String.t())"
    assert %{actions?: true, open_label: nil} = model.ui.hover_popup
    model
  end

  @spec diagnostic_hover?(Model.t()) :: boolean()
  defp diagnostic_hover?(model) do
    case hover_lines(model, false) do
      [first | _rest] when first in [@diagnostic_error, @diagnostic_warning] ->
        true

      [first | rest] ->
        first =~ @diagnostic and Enum.any?(rest, &String.contains?(&1, "Returns a greeting"))

      [] ->
        false
    end
  end

  @spec diagnostic_hover(Model.t()) :: Model.t()
  defp diagnostic_hover(model) do
    assert [diagnostic, "", _language, signature, _fence, "", docs] = hover_lines(model, false)
    assert diagnostic =~ @diagnostic
    assert signature =~ "greet(name :: String.t())"
    assert docs =~ "Returns a greeting"
    assert %{actions?: true, open_label: nil} = model.ui.hover_popup
    model
  end

  @spec focused_hover?(Model.t()) :: boolean()
  defp focused_hover?(model) do
    Enum.any?(hover_lines(model, true), &String.contains?(&1, "greet(name :: String.t())"))
  end

  @spec focused_hover(Model.t()) :: Model.t()
  defp focused_hover(model) do
    assert focused_hover?(model)
    assert %{actions?: true, open_label: nil} = model.ui.hover_popup
    model
  end

  @spec hover_lines(Model.t(), boolean()) :: [String.t()]
  defp hover_lines(
         %Model{ui: %{hover_popup: %{visible?: true, focused?: focused, content_lines: lines}}},
         focused
       ) do
    Enum.map(lines, fn line -> Enum.map_join(line.segments, & &1.text) end)
  end

  defp hover_lines(%Model{}, _focused), do: []
end
