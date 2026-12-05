defmodule Minga.RenderModel.Window.Gutter do
  @moduledoc """
  Pre-resolved gutter state for one window.
  """

  alias Minga.RenderModel.Window.GutterEntry
  alias Minga.RenderModel.Window.Row

  @type line_number_style :: :hybrid | :absolute | :relative | :none

  @typedoc """
  The whole document's diagnostics for the scrollbar overview: the publication revision and one mark per source line where a diagnostic starts, with the most severe severity there, in ascending line order. Nil when the document has none.
  """
  @type diagnostic_overview ::
          {pos_integer(), [{non_neg_integer(), :error | :warning | :info | :hint}]} | nil

  @enforce_keys [
    :window_id,
    :content_row,
    :content_col,
    :content_height,
    :is_active,
    :content_width,
    :cursor_line,
    :line_number_style,
    :line_number_width,
    :sign_col_width,
    :entries
  ]
  defstruct window_id: 0,
            content_row: 0,
            content_col: 0,
            content_height: 0,
            is_active: false,
            content_width: 0,
            cursor_line: 0,
            cursor_diagnostic: nil,
            diagnostic_overview: nil,
            line_number_style: :none,
            line_number_width: 0,
            sign_col_width: 0,
            entries: [],
            authorship: nil,
            review_marks: %{}

  @type t :: %__MODULE__{
          window_id: non_neg_integer(),
          content_row: non_neg_integer(),
          content_col: non_neg_integer(),
          content_height: non_neg_integer(),
          is_active: boolean(),
          content_width: non_neg_integer(),
          cursor_line: non_neg_integer(),
          cursor_diagnostic: String.t() | nil,
          diagnostic_overview: diagnostic_overview(),
          line_number_style: line_number_style(),
          line_number_width: non_neg_integer(),
          sign_col_width: non_neg_integer(),
          entries: [GutterEntry.t()] | __MODULE__.ResidentRows.t(),
          authorship: __MODULE__.Authorship.t() | nil,
          review_marks: %{optional(Row.row_id()) => :removed | :added}
        }
  @doc "Retires keyboard ownership while preserving the committed gutter geometry."
  @spec deactivate(t()) :: t()
  def deactivate(%__MODULE__{} = gutter), do: %{gutter | is_active: false, cursor_diagnostic: nil}
end
