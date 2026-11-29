defmodule MingaEditor.Agent.ReviewHighlights do
  @moduledoc """
  Tree-sitter highlight results for the two sides of the staged Diff Review.

  The review shows removed lines from the original text and added lines from the agent's post-image, so each side needs its own parse. This value records which source texts the current review wants, which parses are still pending, and which results arrived. The Editor starts each parse off its own process (see `MingaEditor.Agent.ReviewHighlightWorkflow`) and installs results with `complete/3`; the renderer reads ready results with `sides/1` and renders flat diff colors until they exist.

  Results are keyed by language and a SHA-256 digest of the side's text, so an unchanged side keeps its result across review revisions and a stale result for replaced text is dropped. A result's per-line records are packed into one binary (`Minga.Language.Highlight.LineSpans.pack/1`) so that copying the render snapshot to the Renderer process does not copy one term per line.
  """

  alias Minga.Language.Filetype
  alias Minga.Language.Grammar
  alias Minga.Language.Highlight.LineSpans
  alias MingaEditor.Agent.DiffReview

  @typedoc "Which text a result highlights: the original (removed and context lines) or the post-image (added lines)."
  @type side :: :old | :new

  @typedoc "Identifies one highlighted source text."
  @type key :: {language :: String.t(), digest :: binary()}

  @typedoc "A parse outcome. The line records are packed by `Minga.Language.Highlight.LineSpans.pack/1`."
  @type result :: {:ready, [String.t()], binary()} | :unavailable

  @typedoc "A parse the owning process must start."
  @type request :: {key(), language :: String.t(), source :: String.t()}

  @typedoc "A ready result for one side, as read by the renderer."
  @type ready :: {key(), [String.t()], binary()}

  @typep entry :: :pending | result()
  @typep source :: {String.t(), [String.t()], [Minga.Core.Diff.hunk()]} | nil

  @type t :: %__MODULE__{
          source: source(),
          wanted: %{side() => key()},
          entries: %{key() => entry()}
        }

  defstruct source: nil, wanted: %{}, entries: %{}

  @doc "Creates an empty result set."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Reconciles the wanted parses with the review currently in the preview.

  Returns `:unchanged` without hashing when the review's path, post-image, and hunks are the same terms as the last plan. Otherwise returns the next value and the parses to start; reused results stay, results for replaced text are dropped, and a file without a registered grammar wants nothing.
  """
  @spec plan(t(), DiffReview.t() | nil) :: :unchanged | {:planned, t(), [request()]}
  def plan(%__MODULE__{source: nil, entries: entries}, nil) when map_size(entries) == 0,
    do: :unchanged

  def plan(%__MODULE__{}, nil), do: {:planned, new(), []}

  def plan(%__MODULE__{source: source} = store, %DiffReview{} = review) do
    case review_source(review) do
      ^source -> :unchanged
      next -> plan_source(store, review, next)
    end
  end

  @doc """
  Installs a parse outcome when the result set still waits for it.

  Returns `:stale` when the review moved on to different text before the parse finished, so the caller does not render for it.
  """
  @spec complete(t(), key(), result()) :: {:accepted, t()} | :stale
  def complete(%__MODULE__{entries: entries} = store, key, result) do
    case Map.fetch(entries, key) do
      {:ok, :pending} -> {:accepted, %{store | entries: Map.put(entries, key, result)}}
      _missing_or_done -> :stale
    end
  end

  @doc """
  Prepares the value for a background tab whose Editor messages will not reach it.

  Drops pending parses, whose results would arrive while the value is stashed and be discarded, and clears the planning identity so the next plan after the tab returns requests them again. Ready and unavailable results stay.
  """
  @spec suspend(t()) :: t()
  def suspend(%__MODULE__{entries: entries} = store) do
    %{
      store
      | source: nil,
        entries: Map.reject(entries, fn {_key, entry} -> entry == :pending end)
    }
  end

  @doc "Returns the ready result for each side of the review, or `nil` for a side that is pending or has no grammar."
  @spec sides(t()) :: %{side() => ready() | nil}
  def sides(%__MODULE__{wanted: wanted, entries: entries}) do
    Map.new([:old, :new], fn side -> {side, ready(wanted, entries, side)} end)
  end

  @doc "Drops the planning identity, which only the Editor needs, from a renderer snapshot."
  @spec render_snapshot(t()) :: t()
  def render_snapshot(%__MODULE__{source: nil} = store), do: store
  def render_snapshot(%__MODULE__{} = store), do: %{store | source: nil}

  @doc "Converts a parser highlight outcome into a packed result."
  @spec pack_result(Minga.Parser.SnippetState.result() | term()) :: result()
  def pack_result({:ok, names, lines}) when is_list(names) and is_tuple(lines),
    do: {:ready, names, LineSpans.pack(lines)}

  def pack_result(_unsupported_or_failed), do: :unavailable

  @spec plan_source(t(), DiffReview.t(), source()) :: {:planned, t(), [request()]}
  defp plan_source(store, review, source) do
    case language(review.path) do
      {:ok, language} ->
        texts = %{
          old: review |> DiffReview.original_lines() |> Enum.join("\n"),
          new: Enum.join(review.after_lines, "\n")
        }

        wanted = Map.new(texts, fn {side, text} -> {side, key(language, text)} end)

        # A pending entry is re-requested: its result may have been discarded, and a duplicate result is stale.
        retained =
          store.entries
          |> Map.take(Map.values(wanted))
          |> Map.reject(fn {_key, entry} -> entry == :pending end)

        requests =
          texts
          |> Enum.map(fn {side, text} -> {Map.fetch!(wanted, side), language, text} end)
          |> Enum.uniq_by(fn {key, _language, _text} -> key end)
          |> Enum.reject(fn {key, _language, _text} -> Map.has_key?(retained, key) end)

        entries =
          Enum.reduce(requests, retained, fn {key, _language, _text}, entries ->
            Map.put(entries, key, :pending)
          end)

        {:planned, %__MODULE__{source: source, wanted: wanted, entries: entries}, requests}

      :unsupported ->
        {:planned, %__MODULE__{source: source}, []}
    end
  end

  @spec review_source(DiffReview.t()) :: source()
  defp review_source(%DiffReview{path: path, after_lines: lines, hunks: hunks}),
    do: {path, lines, hunks}

  @spec language(String.t()) :: {:ok, String.t()} | :unsupported
  defp language(path), do: path |> Filetype.detect() |> Grammar.language_for_filetype()

  @spec key(String.t(), String.t()) :: key()
  defp key(language, text), do: {language, :crypto.hash(:sha256, text)}

  @spec ready(%{side() => key()}, %{key() => entry()}, side()) :: ready() | nil
  defp ready(wanted, entries, side) do
    with {:ok, key} <- Map.fetch(wanted, side),
         {:ok, {:ready, names, packed}} <- Map.fetch(entries, key) do
      {key, names, packed}
    else
      _pending_or_unwanted -> nil
    end
  end
end
