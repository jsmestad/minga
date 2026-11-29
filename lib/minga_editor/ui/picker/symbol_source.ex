defmodule MingaEditor.UI.Picker.SymbolSource do
  @moduledoc """
  Picker source for tree-sitter document symbols in the active buffer.

  `open/1` asks the parser for the active buffer's symbols, which come from its `tags.scm` query, and opens the picker with them in the source context. For a buffer without tag support, or without a parser, no picker opens.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Buffer
  alias Minga.Language.Symbol
  alias Minga.Parser.Manager, as: ParserManager
  alias MingaEditor.PickerUI
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Source

  @doc """
  Opens the picker on the active buffer's document symbols.

  The parser request blocks the Editor until the answer arrives, at most the rest of the buffer's parse in flight, so keys typed after `SPC s i` reach the open picker.
  """
  @spec open(EditorState.t()) :: EditorState.t()
  def open(%{workspace: %{buffers: %{active: buffer}}} = state) when is_pid(buffer) do
    symbols = ParserManager.request_document_symbols(buffer, state.parser.parser_manager)
    PickerUI.open(state, __MODULE__, %{document_symbols: symbols})
  end

  @impl true
  @spec title() :: String.t()
  def title, do: "Document symbols"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{picker_ui: %{context: %{document_symbols: symbols}}})
      when is_list(symbols),
      do: Enum.map(symbols, &format_candidate/1)

  def candidates(%Context{}), do: []

  @impl true
  @spec on_select(Item.t(), EditorState.t()) :: EditorState.t()
  def on_select(%Item{id: {row, col}}, %{workspace: %{buffers: %{active: buffer}}} = state)
      when is_integer(row) and is_integer(col) and is_pid(buffer) do
    Buffer.move_to(buffer, {row, col})
    MingaEditor.WindowFocus.remember_active_cursor(state)
  end

  def on_select(_item, state), do: state

  @impl true
  @spec on_cancel(EditorState.t()) :: EditorState.t()
  def on_cancel(state), do: Source.restore_or_keep(state)

  @spec format_candidate(Symbol.t()) :: Item.t()
  defp format_candidate(%Symbol{kind: kind, name: name, range: {row, col, _end_row, _end_col}}) do
    %Item{
      id: {row, col},
      label: "#{kind_icon(kind)} #{name}",
      description: "line #{row + 1}",
      annotation: kind_label(kind)
    }
  end

  @spec kind_icon(Symbol.kind()) :: String.t()
  defp kind_icon(:function), do: "ƒ"
  defp kind_icon(:module), do: "M"
  defp kind_icon(:method), do: "m"
  defp kind_icon(:interface), do: "I"
  defp kind_icon(:test), do: "✓"

  @spec kind_label(Symbol.kind()) :: String.t()
  defp kind_label(:function), do: "function"
  defp kind_label(:module), do: "module"
  defp kind_label(:method), do: "method"
  defp kind_label(:interface), do: "interface"
  defp kind_label(:test), do: "test"
end
