defmodule MingaEditor.Agent.TaskReview do
  @moduledoc "The task review tree. File history supplies offers; the tree records completed decisions and never decides from a line number."

  alias Minga.Buffer.Document
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.UndoHistory
  alias Minga.Design.Tokens

  @type key :: {pid(), UndoHistory.review_location()}
  @type entry ::
          {key(), String.t(), Document.position() | nil, BufferProcess.review_target(),
           BufferProcess.task_review_detail()}
  @type decision :: :keep | :reject
  @type location :: MingaEditor.Quickfix.entry()
  @type file_offer :: {pid(), String.t(), BufferProcess.task_review_offer()}
  @type diff_line :: {:added | :removed | :hunk | :note, String.t()}
  @type status :: {Tokens.state_id() | nil, non_neg_integer()} | nil
  @type file_decision ::
          {Path.t(), non_neg_integer(), non_neg_integer(),
           Minga.Buffer.ReviewHunks.counts() | nil}
  @type receipt_counts :: Minga.Buffer.Process.reject_counts()
  @type t :: %__MODULE__{
          task: String.t(),
          title: String.t(),
          root: Path.t() | nil,
          status: status(),
          pending: [entry()],
          decisions: [file_decision()],
          reject_receipts: %{pid() => receipt_counts()},
          unavailable: [String.t()],
          all: [{pid(), BufferProcess.review_target()}],
          selected: key() | nil,
          inline_diff: {key(), [diff_line()]} | nil,
          celebrate?: boolean()
        }

  @enforce_keys [:task, :title]
  defstruct [
    :task,
    :title,
    :root,
    :status,
    :selected,
    :inline_diff,
    pending: [],
    decisions: [],
    unavailable: [],
    reject_receipts: %{},
    all: [],
    celebrate?: false
  ]

  @spec new(String.t(), String.t()) :: t()
  def new(task, title), do: %__MODULE__{task: task, title: title}

  @spec describe(t(), String.t(), Path.t() | nil, status()) :: t()
  def describe(%__MODULE__{} = review, title, root, status),
    do: %{review | title: title, root: root, status: status}

  @doc "Updates from one set of file observations. A missing history blocks completion, even when there are no offers."
  @spec refresh(t(), [file_offer()], [String.t()], %{pid() => receipt_counts()}) :: t()
  def refresh(%__MODULE__{} = review, files, unavailable, reject_receipts \\ %{}) do
    files = Enum.sort_by(files, &elem(&1, 1))

    pending =
      for {buffer, path, {entries, _, _}} <- files,
          {unit, target, ranges, detail} <- Enum.sort_by(entries, &elem(&1, 2)) do
        {{buffer, unit}, path, first_position(ranges), target, detail}
      end

    all = for {buffer, _, {_, target, _}} <- files, target != nil, do: {buffer, target}

    decisions =
      for {_, path, {_, _, {kept, rejected, kept_lines}}} <- files,
          kept + rejected > 0,
          do: {path, kept, rejected, kept_lines}

    celebrate? =
      pending == [] and unavailable == [] and decisions != [] and
        (review.celebrate? or review.pending != [])

    %{
      review
      | pending: pending,
        decisions: decisions,
        reject_receipts: reject_receipts,
        all: all,
        unavailable: Enum.sort(unavailable),
        selected: retained_selection(review.selected, pending),
        inline_diff: nil,
        celebrate?: celebrate?
    }
  end

  @doc "Remembers measured counts only for a confirmed, exact reject receipt."
  @spec record_reject(t(), pid(), UndoHistory.rejected_unit(), Minga.Buffer.ReviewHunks.counts()) ::
          t()
  def record_reject(%__MODULE__{} = review, buffer, receipt, counts) do
    receipts =
      Map.update(
        review.reject_receipts,
        buffer,
        %{receipt => counts},
        &Map.put(&1, receipt, counts)
      )

    %{review | reject_receipts: receipts}
  end

  @doc "Preserves a preview through refresh only while its displayed offer is unchanged."
  @spec retain_preview(t(), t()) :: t()
  def retain_preview(review, %__MODULE__{inline_diff: {key, _} = diff} = prior) do
    {^key, _, _, offer, _} = selected(prior)

    if match?({^key, _, _, ^offer, _}, selected(review)),
      do: %{review | inline_diff: diff},
      else: review
  end

  def retain_preview(review, %__MODULE__{}), do: review

  @spec first_position([{Document.position(), Document.position()}]) :: Document.position() | nil
  defp first_position([{position, _} | _]), do: position
  defp first_position([]), do: nil

  @spec retained_selection(key() | nil, [entry()]) :: key() | nil
  defp retained_selection(_key, []), do: nil

  defp retained_selection(key, [{first, _, _, _, _} | _] = pending) do
    if List.keymember?(pending, key, 0), do: key, else: first
  end

  @spec selected(t()) :: entry() | nil
  def selected(%__MODULE__{pending: pending, selected: key}), do: List.keyfind(pending, key, 0)

  @doc "Returns the selected offer's one-based position among pending changes in that file."
  @spec selected_position(t()) ::
          {pid(), Path.t(), BufferProcess.review_target(), pos_integer(), pos_integer()} | nil
  def selected_position(%__MODULE__{} = review) do
    case selected(review) do
      {{buffer, _} = key, path, _, target, _} ->
        {ordinal, total} = file_position(review.pending, key, buffer, path, 0, 0)
        {buffer, path, target, ordinal, total}

      nil ->
        nil
    end
  end

  @spec file_position([entry()], key(), pid(), Path.t(), non_neg_integer(), non_neg_integer()) ::
          {non_neg_integer(), non_neg_integer()}
  defp file_position([{key, path, _, _, _} | rest], key, buffer, path, _, total),
    do: file_position(rest, key, buffer, path, total + 1, total + 1)

  defp file_position([{{buffer, _}, path, _, _, _} | rest], key, buffer, path, ordinal, total),
    do: file_position(rest, key, buffer, path, ordinal, total + 1)

  defp file_position([_ | rest], key, buffer, path, ordinal, total),
    do: file_position(rest, key, buffer, path, ordinal, total)

  defp file_position([], _key, _buffer, _path, ordinal, total), do: {ordinal, total}

  @doc "Selects an exact offered change, leaving an already-selected preview open."
  @spec select(t(), key() | nil) :: t()
  def select(%__MODULE__{selected: key} = review, key), do: review

  def select(%__MODULE__{} = review, key) do
    if List.keymember?(review.pending, key, 0),
      do: %{review | selected: key, inline_diff: nil},
      else: review
  end

  @spec navigate(t(), :next | :previous) :: t()
  def navigate(%__MODULE__{pending: []} = review, _), do: review

  def navigate(%__MODULE__{} = review, direction) do
    key = review.selected

    entry =
      case direction do
        :next -> next_entry(review.pending, key, hd(review.pending))
        :previous -> previous_entry(review.pending, key, nil)
      end

    %{review | selected: elem(entry, 0), inline_diff: nil}
  end

  @spec next_entry([entry()], key() | nil, entry()) :: entry()
  defp next_entry([{key, _, _, _, _}, next | _], key, _first), do: next
  defp next_entry([_ | rest], key, first), do: next_entry(rest, key, first)
  defp next_entry([], _key, first), do: first

  @spec previous_entry([entry()], key() | nil, entry() | nil) :: entry()
  defp previous_entry([{key, _, _, _, _} | _], key, previous) when previous != nil, do: previous
  defp previous_entry([entry | rest], key, _previous), do: previous_entry(rest, key, entry)
  defp previous_entry([], _key, previous), do: previous

  @spec show_diff(t(), key(), [diff_line()]) :: t()
  def show_diff(%__MODULE__{selected: key} = review, key, lines),
    do: %{review | inline_diff: {key, lines}}

  def show_diff(%__MODULE__{} = review, _superseded, _lines), do: review

  @spec hide_diff(t()) :: t()
  def hide_diff(%__MODULE__{} = review), do: %{review | inline_diff: nil}

  @doc "The shared locations projection includes only unreviewed changes, in tree order."
  @spec locations(t()) :: [location()]
  def locations(%__MODULE__{pending: pending}) do
    for {{buffer, unit}, path, position, _, _} <- pending, position != nil do
      {path, position, {:review_unit, buffer, unit}}
    end
  end
end
