defmodule MingaEditor.RenderModel.Window.WindowDiagnostics do
  @moduledoc """
  Renderer-retained view of one URI's committed diagnostics.

  The value keeps the publication revision, the raw merged list in published order, the document-wide overview (the most severe diagnostic starting on each line, in line order) and a line interval index. It is rebuilt only when `Minga.Diagnostics` reports a different revision, so an unchanged frame reuses the same terms without copying a diagnostic list. Windows showing the same URI share one value per frame.

  `visible/3` returns the diagnostics whose line span can touch a source line range, in original published order with duplicates preserved. Callers apply their own exact predicate to that bounded candidate set, so per-window work follows the visible matches rather than the URI's total diagnostic count.
  """

  alias Minga.Core.IntervalTree
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic

  @max_cursor_message_bytes 4096

  @enforce_keys [:revision, :diagnostics, :overview, :index]
  defstruct @enforce_keys

  @typedoc "One overview mark: a source line and the most severe diagnostic that starts on it."
  @type mark :: {non_neg_integer(), Diagnostic.severity()}

  @type t :: %__MODULE__{
          revision: Diagnostics.revision(),
          diagnostics: [Diagnostic.t()],
          overview: [mark()],
          index: IntervalTree.t()
        }

  @typedoc "The conditional lookup result returned by `Minga.Diagnostics.changed_since/3`."
  @type change ::
          :unchanged
          | {:changed, Diagnostics.revision(), [Diagnostic.t()], Diagnostics.gutter_signs()}

  @doc "Returns the value for a URI with no diagnostics (revision 0)."
  @spec empty() :: t()
  def empty, do: %__MODULE__{revision: 0, diagnostics: [], overview: [], index: nil}

  @doc "Applies a conditional lookup result. An unchanged revision returns the same value."
  @spec apply_change(t(), change()) :: t()
  def apply_change(%__MODULE__{} = current, :unchanged), do: current
  def apply_change(%__MODULE__{}, {:changed, 0, [], _signs}), do: empty()

  def apply_change(%__MODULE__{}, {:changed, revision, diagnostics, _signs})
      when is_integer(revision) and revision > 0 and is_list(diagnostics) do
    %__MODULE__{
      revision: revision,
      diagnostics: diagnostics,
      overview: build_overview(diagnostics),
      index: build_index(diagnostics)
    }
  end

  @doc "Returns the `{revision, diagnostics}` pair consumed by resident semantic layers."
  @spec snapshot(t()) :: {Diagnostics.revision(), [Diagnostic.t()]}
  def snapshot(%__MODULE__{revision: revision, diagnostics: diagnostics}),
    do: {revision, diagnostics}

  @doc """
  Returns diagnostics whose line span intersects `first_line..last_line`, in published order.

  The span of a malformed range (end before start) is taken from its smaller to its larger line, so the result is a superset of every diagnostic an overlap predicate on either endpoint could accept.
  """
  @spec visible(t(), non_neg_integer(), non_neg_integer()) :: [Diagnostic.t()]
  def visible(%__MODULE__{index: nil}, _first_line, _last_line), do: []
  def visible(%__MODULE__{}, first_line, last_line) when last_line < first_line, do: []

  def visible(%__MODULE__{index: index}, first_line, last_line) do
    index
    |> IntervalTree.query_lines(first_line, last_line)
    |> Enum.map(& &1.value)
    |> Enum.sort()
    |> Enum.map(fn {_position, diagnostic} -> diagnostic end)
  end

  @doc "Returns the most severe one-line diagnostic message, breaking ties by published order."
  @spec cursor_message(t(), non_neg_integer()) :: String.t() | nil
  def cursor_message(%__MODULE__{index: index}, line) do
    index
    |> IntervalTree.query_lines(line, line)
    |> Enum.reduce(nil, fn %{value: {_position, %Diagnostic{range: range}} = entry}, best ->
      touches_line? =
        range.start_line <= line and
          (line < range.end_line or
             (line == range.end_line and (line == range.start_line or range.end_col > 0)))

      if touches_line?, do: prefer_cursor_diagnostic(entry, best), else: best
    end)
    |> format_cursor_message()
  end

  @typep indexed_diagnostic :: {non_neg_integer(), Diagnostic.t()}

  @spec prefer_cursor_diagnostic(indexed_diagnostic(), indexed_diagnostic() | nil) ::
          indexed_diagnostic()
  defp prefer_cursor_diagnostic(entry, nil), do: entry

  defp prefer_cursor_diagnostic({position, candidate} = entry, {best_position, incumbent} = best) do
    case Diagnostic.compare_severity(candidate.severity, incumbent.severity) do
      :lt -> entry
      :eq when position < best_position -> entry
      _ -> best
    end
  end

  @spec format_cursor_message(indexed_diagnostic() | nil) :: String.t() | nil
  defp format_cursor_message(nil), do: nil

  defp format_cursor_message({_position, %Diagnostic{source: source, message: message}}) do
    [first | _] = String.split(message, ["\r", "\n"], parts: 2)
    text = first |> String.replace(~r/\p{Cc}/u, " ") |> String.trim()

    case {source, text} do
      {_, ""} -> nil
      {value, text} when value in [nil, ""] -> fit_cursor_message(text)
      {value, text} -> fit_cursor_message(String.replace(value, ~r/\p{Cc}/u, " ") <> ": " <> text)
    end
  end

  @spec fit_cursor_message(String.t()) :: String.t()
  defp fit_cursor_message(text) when byte_size(text) <= @max_cursor_message_bytes, do: text

  defp fit_cursor_message(text) do
    String.byte_slice(text, 0, @max_cursor_message_bytes - byte_size("…")) <> "…"
  end

  # The scrollbar overview marks where a diagnostic starts, with the most severe one on that line.
  @spec build_overview([Diagnostic.t()]) :: [mark()]
  defp build_overview(diagnostics) do
    diagnostics
    |> Enum.reduce(%{}, fn %Diagnostic{range: range, severity: severity}, marks ->
      Map.update(marks, range.start_line, severity, &Diagnostic.more_severe(&1, severity))
    end)
    |> Enum.sort()
  end

  @spec build_index([Diagnostic.t()]) :: IntervalTree.t()
  defp build_index(diagnostics) do
    diagnostics
    |> Enum.with_index()
    |> Enum.map(fn {%Diagnostic{range: range} = diagnostic, position} ->
      low = min(range.start_line, range.end_line)
      high = max(range.start_line, range.end_line)
      # The published position is the id. With make_ref/0 ids, 10,000 retained
      # references multiplied renderer major GCs on publication frames (#3488).
      %{id: position, start: {low, 0}, end_: {high + 1, 0}, value: {position, diagnostic}}
    end)
    |> IntervalTree.from_list()
  end
end
