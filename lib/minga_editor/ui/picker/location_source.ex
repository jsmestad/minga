defmodule MingaEditor.UI.Picker.LocationSource do
  @moduledoc """
  Picker source for navigating a list of file locations.

  Used by find-references, workspace symbols, call hierarchy, and any
  feature that produces a list of `{file_path, line, col, label}` items.

  The caller opens the picker with a context map containing a `:locations`
  key (list of location tuples) and an optional `:title` key.

  ## Usage

      locations = [
        {"/path/to/file.ex", 10, 4, "def my_function(arg)"},
        {"/path/to/other.ex", 25, 8, "  my_function(value)"}
      ]

      PickerUI.open(state, LocationSource, %{locations: locations, title: "References"})
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaEditor.LspLocationNavigation
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Source

  @impl true
  @spec title() :: String.t()
  def title, do: "Locations"

  @impl true
  @spec preview?() :: boolean()
  def preview?, do: true

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{picker_ui: %{context: %{locations: locations}}} = ctx)
      when is_list(locations) do
    root = project_root(ctx)
    Enum.map(locations, &format_location(&1, root))
  end

  def candidates(_state), do: []

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(
        %Item{id: {path, line, col}, meta: %{lsp_encoding: encoding}},
        state
      )
      when encoding in [:utf8, :utf16, :utf32] do
    LspLocationNavigation.open(state, path, {line, col}, encoding)
  end

  def on_select(%Item{id: {path, line, col}}, state) do
    LspLocationNavigation.open(state, path, {line, col}, nil)
  end

  @impl true
  @spec on_cancel(term()) :: term()
  def on_cancel(state) do
    Source.restore_or_keep(state)
  end

  # ── Private ────────────────────────────────────────────────────────────────

  @spec format_location(
          {String.t(), non_neg_integer(), non_neg_integer(), String.t()},
          String.t() | nil
        ) :: Item.t()
  defp format_location({path, line, col, label}, root),
    do: format_location({path, line, col, label, %{}}, root)

  @spec format_location(
          {String.t(), non_neg_integer(), non_neg_integer(), String.t(), map()},
          String.t() | nil
        ) :: Item.t()
  defp format_location({path, line, col, label, meta}, root) do
    display_path = shorten_path(path, root)
    line_num = line + 1
    col_num = col + 1

    %Item{
      id: {path, line, col},
      label: "#{display_path}:#{line_num}:#{col_num}",
      description: String.trim(label),
      meta: meta
    }
  end

  @spec project_root(Context.t()) :: String.t() | nil
  defp project_root(%Context{picker_ui: %{context: %{project_root: root}}})
       when is_binary(root) or is_nil(root),
       do: root

  defp project_root(%Context{file_tree: %{project_root: root}}) when is_binary(root), do: root
  defp project_root(_ctx), do: Minga.Project.root()

  @spec shorten_path(String.t(), String.t() | nil) :: String.t()
  defp shorten_path(path, nil), do: path
  defp shorten_path(path, root), do: Path.relative_to(path, root)
end
