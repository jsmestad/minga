defmodule Minga.Test.Storyboard.Scenarios.Code do
  @moduledoc "Registry entries for the `code` journey: diagnostics, hover, code actions and references."

  import ExUnit.Assertions
  import Minga.Test.Storyboard.Assertions

  alias Minga.Diagnostics.Diagnostic
  alias Minga.Test.Storyboard.Check
  alias Minga.Test.Storyboard.Entry
  alias Minga.Test.Storyboard.Model
  alias Minga.Test.Storyboard.Scenarios.Edit
  alias Minga.Test.Storyboard.Session

  @search Session.default_file()
  @root "lib/ledger/workspace/root.ex"

  # The cursor sits on the captured parser in `search_with_rg/4`, and the hover documents it.
  @hover_line 318
  @hover_doc """
  ```elixir
  parse_rg_json_line(line :: String.t()) :: {:ok, match()} | :skip
  ```

  Parses a single ripgrep JSON line into a match map.

  Returns `{:ok, match}` for match lines and `:skip` for summary and context lines. The match keeps the file, line, column and text that ripgrep reported, so UTF-8 text such as `Café Crème 東京駅 ☕` comes back exactly as written.

  ## Examples

  ```elixir
  json = ~s({"type":"match","data":{"path":{"text":"lib/foo.ex"},"lines":{"text":"defmodule Foo\\n"},"line_number":1,"submatches":[{"match":{"text":"Foo"},"start":10,"end":13}]}})
  parse_rg_json_line(json)
  #=> {:ok, %{file: "lib/foo.ex", line: 1, col: 10, text: "defmodule Foo"}}
  ```

  See the [ripgrep JSON output reference](https://docs.rs/grep-printer/latest/grep_printer/struct.JSON.html) for every message type.
  """
  @hover_summary "Parses a single ripgrep JSON line into a match map."
  @hover_signature "parse_rg_json_line(line :: String.t())"

  @diagnostic "Function parse_rg_json_line/1 is public but only called inside Ledger.Search.ProjectSearch"
  @diagnostic_error "The pattern %{col: 0} can never match the type %{col: pos_integer()}"
  @diagnostic_warning "variable \"flags\" is unused (if the variable is not meant to be used, prefix it with an underscore)"
  @diagnostic_info "Say how long the scan ran before it timed out"

  # A working day's problems: three in the open file below the cursor (error first), two more in another file.
  @diagnostics [
    {@search,
     [
       {:error, 295, "col: 0", @diagnostic_error},
       {:warning, 314, "flags", @diagnostic_warning},
       {:info, 380, ~S'"#{label} timed out"', @diagnostic_info}
     ]},
    {@root,
     [
       {:warning, 7, "@max_symlink_depth",
        "module attribute @max_symlink_depth was set but never used"},
       {:error, 86, "canonical_path",
        "undefined function canonical_path/1 (expected Ledger.Workspace.Root to define such a function or for it to be imported, but none are available)"}
     ]}
  ]

  # The open file's diagnostic lines: `] e` and `[ e` step between them.
  @in_file_lines for {file, records} <- @diagnostics,
                     file == @search,
                     {_severity, line, _token, _message} <- records,
                     do: line

  @doc "Every `code` entry."
  @spec entries() :: [Entry.t()]
  def entries do
    [
      Entry.built("code.diagnostics.in_file",
        start: [diagnostics: diagnostics()],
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
        start: [cursor: hover_position(), hover_source: [markdown: @hover_doc]],
        reach: "K",
        recognize: fn model ->
          Enum.any?(hover_lines(model, false), &String.contains?(&1, @hover_summary)) and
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
          cursor: hover_position(),
          diagnostics: diagnostics([{:warning, @hover_line, "parse_rg_json_line", @diagnostic}]),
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
        start: [diagnostics: diagnostics()],
        reach: "SPC c x",
        recognize: &diagnostics_listing?/1,
        checks: [
          Check.new("the open file's three diagnostics appear in the focused drawer", fn model ->
            drawer = model.ui.diagnostics_drawer
            assert drawer.focused?

            assert {
                     {selected, {295, 15}, :error, @diagnostic_error, _},
                     {_, {314, 41}, :warning, @diagnostic_warning, _},
                     {_, {380, 17}, :info, @diagnostic_info, _}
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
              |> assert_notice("No code actions at 294:22 (no language server)", [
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
              |> assert_notice("No references to normalize_path (no server)", [
                {"SPC s p", "search the project"}
              ])
              |> assert_resting()
            end
          )
        ]
      ),
      Entry.built("code.hover.focused",
        start: [cursor: hover_position(), hover_source: [markdown: @hover_doc]],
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

  @spec hover_position() :: Minga.Buffer.Document.position()
  defp hover_position, do: Session.fixture_position(@search, @hover_line, "parse_rg_json_line")

  # The working day's diagnostics, with `extra` records added to the open file.
  @spec diagnostics([{Diagnostic.severity(), non_neg_integer(), String.t(), String.t()}]) ::
          [{Path.t(), [Diagnostic.t()]}]
  defp diagnostics(extra \\ []) do
    for {file, records} <- @diagnostics do
      records = if file == @search, do: extra ++ records, else: records
      {file, Enum.map(records, &diagnostic(file, &1))}
    end
  end

  # A diagnostic on the first occurrence of `token` on a 0-indexed line of a fixture file.
  @spec diagnostic(Path.t(), {Diagnostic.severity(), non_neg_integer(), String.t(), String.t()}) ::
          Diagnostic.t()
  defp diagnostic(file, {severity, line, token, message}) do
    {line, col} = Session.fixture_position(file, line, token)

    %Diagnostic{
      range: %{start_line: line, start_col: col, end_line: line, end_col: col + byte_size(token)},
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
               data: %{cursor: %{line: line}, diagnostics: %{counts: {1, 1, 1, 0}}}
             }
           }
         } = model
       )
       when line in @in_file_lines,
       do: Edit.home?(model)

  defp in_file_diagnostics?(_model), do: false

  @spec compact_hover(Model.t()) :: Model.t()
  defp compact_hover(model) do
    assert [heading, signature, _fence, "", @hover_summary] = hover_lines(model, false)

    assert heading =~ "elixir"
    assert signature =~ @hover_signature
    assert %{actions?: true, open_label: nil} = model.ui.hover_popup
    model
  end

  @spec diagnostic_hover?(Model.t()) :: boolean()
  defp diagnostic_hover?(model) do
    case leading_diagnostic(hover_lines(model, false)) do
      {diagnostic, _rest}
      when diagnostic in [@diagnostic_error, @diagnostic_warning, @diagnostic_info] ->
        true

      {diagnostic, rest} ->
        diagnostic =~ @diagnostic and Enum.any?(rest, &String.contains?(&1, @hover_summary))

      nil ->
        false
    end
  end

  @spec diagnostic_hover(Model.t()) :: Model.t()
  defp diagnostic_hover(model) do
    assert {diagnostic, [_language, signature, _fence, "", docs]} =
             leading_diagnostic(hover_lines(model, false))

    assert diagnostic =~ @diagnostic
    assert signature =~ @hover_signature
    assert docs =~ @hover_summary
    assert %{actions?: true, open_label: nil} = model.ui.hover_popup
    model
  end

  # A diagnostic longer than the hover wraps: rejoin its lines up to the blank separator, and return the lines after it.
  @spec leading_diagnostic([String.t()]) :: {String.t(), [String.t()]} | nil
  defp leading_diagnostic([]), do: nil

  defp leading_diagnostic(lines) do
    {diagnostic, rest} = Enum.split_while(lines, &(&1 != ""))
    {diagnostic |> Enum.join(" ") |> String.split() |> Enum.join(" "), Enum.drop(rest, 1)}
  end

  @spec focused_hover?(Model.t()) :: boolean()
  defp focused_hover?(model) do
    Enum.any?(hover_lines(model, true), &String.contains?(&1, @hover_signature))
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
