defmodule MingaEditor.Agent.TaskReview.Presentation do
  @moduledoc "Projects the task review buffer's text, theme roles, cursor, and source-byte hit targets."

  alias Minga.Core.Decorations
  alias Minga.Core.Face
  alias Minga.Core.Unicode
  alias MingaEditor.Agent.TaskReview
  alias MingaEditor.UI.Theme

  @type action :: {:select, TaskReview.key()} | {:command, atom()}
  @type targets :: %{
          optional(non_neg_integer()) => [{non_neg_integer(), pos_integer(), action()}]
        }
  @typep role ::
           :plain
           | :heading
           | :title
           | :header_meta
           | :meta
           | :section
           | :file
           | :done
           | :blocked
           | :key
           | :primary_key
           | :action
           | :primary_action
           | :position
           | :current
           | :hunk
           | :added
           | :removed
           | :diff_code
  @typep part :: {String.t(), role()} | {String.t(), role(), action()}
  @typep band :: :header
  @typep row :: {[part()], boolean(), band() | nil}
  @typep span :: {non_neg_integer(), non_neg_integer(), pos_integer(), role()}

  @enforce_keys [:text, :cursor_row, :spans, :targets, :bands]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          text: String.t(),
          cursor_row: non_neg_integer(),
          spans: [span()],
          targets: targets(),
          bands: %{non_neg_integer() => band()}
        }

  @spec build(TaskReview.t()) :: t()
  def build(%TaskReview{} = review) do
    pending_files = Enum.chunk_by(review.pending, &elem(&1, 1))
    paths = inventory(review, pending_files)
    pending = length(review.pending)

    rows =
      List.flatten([
        [row("Task review", :heading, :header), row(title(review, paths), :title, :header)],
        row(summary(review, MapSet.size(paths), pending), :header_meta, :header),
        selected_file(TaskReview.selected(review)),
        outcome(review),
        shortcuts(review),
        pending_rows(review, pending_files),
        unavailable_rows(review),
        decision_rows(review, "Kept", 1),
        decision_rows(review, "Rejected", 2)
      ])

    {text, {_line, cursor, spans, targets, bands}} =
      Enum.map_reduce(rows, {0, 0, [], %{}, %{}}, &emit_row/2)

    %__MODULE__{
      text: IO.iodata_to_binary(text),
      cursor_row: cursor,
      spans: spans,
      targets: targets,
      bands: bands
    }
  end

  @spec action_at(targets(), non_neg_integer(), non_neg_integer()) :: action() | nil
  def action_at(targets, line, byte) do
    Enum.find_value(Map.get(targets, line, []), fn {first, last, action} ->
      if first <= byte and byte < last, do: action
    end)
  end

  @spec decorate(Decorations.t(), t(), Theme.t()) :: Decorations.t()
  def decorate(decs, %__MODULE__{spans: spans, bands: bands}, theme) do
    faces = faces(theme)
    backgrounds = Map.new(bands, fn {line, :header} -> {line, theme.popup.bg} end)

    decs =
      decs
      |> Decorations.remove_group(:task_review)
      |> Decorations.put_generated_row_backgrounds(backgrounds)

    Enum.reduce(spans, decs, fn {line, first, last, role}, acc ->
      Decorations.highlight_group(acc, :task_review, {line, first}, {line, last},
        style: Map.fetch!(faces, role),
        priority: 1
      )
    end)
  end

  @spec inventory(TaskReview.t(), [[TaskReview.entry()]]) ::
          MapSet.t(Path.t())
  defp inventory(review, pending_files) do
    paths =
      Enum.reduce(pending_files, MapSet.new(review.unavailable), fn [{_, path, _, _, _} | _],
                                                                    acc ->
        MapSet.put(acc, path)
      end)

    Enum.reduce(review.decisions, paths, fn {path, _, _}, acc -> MapSet.put(acc, path) end)
  end

  @spec title(TaskReview.t(), MapSet.t(Path.t())) :: String.t()
  defp title(%TaskReview{} = review, paths) do
    title = one_line(review.title)

    if String.downcase(title) in ["", "new task", "minga task", "untitled task"] do
      if MapSet.size(paths) == 1 do
        path = Enum.at(paths, 0)
        "Changes to #{one_line(Path.basename(path))}"
      else
        "Task · #{review.task |> one_line() |> String.slice(0, 20)}"
      end
    else
      title
    end
  end

  @spec summary(TaskReview.t(), non_neg_integer(), non_neg_integer()) :: String.t()
  defp summary(_review, files, 0), do: count(files, "file")

  defp summary(%TaskReview{pending: entries, selected: selected}, files, pending) do
    index = Enum.find_index(entries, &(elem(&1, 0) == selected))
    "Change #{index + 1} of #{pending} · #{count(files, "file")}"
  end

  @spec selected_file(TaskReview.entry() | nil) :: row() | []
  defp selected_file(nil), do: []

  defp selected_file({_, path, _, _, _}),
    do: row("Selected: " <> one_line(Path.basename(path)), :header_meta, :header)

  @spec outcome(TaskReview.t()) :: [row()]
  defp outcome(%TaskReview{pending: [_ | _]}), do: []

  defp outcome(%TaskReview{unavailable: [_ | _]}),
    do: [blank(:header), row("Review incomplete: history unavailable.", :blocked, :header, true)]

  defp outcome(%TaskReview{decisions: []}),
    do: [blank(:header), row("No changes to review.", :title, :header, true)]

  defp outcome(%TaskReview{}),
    do: [blank(:header), row("Passt. All changes reviewed.", :done, :header, true)]

  @typep shortcut :: {String.t(), String.t(), :key | :primary_key, atom()}

  @spec shortcuts(TaskReview.t()) :: [row()]
  defp shortcuts(%TaskReview{pending: [], unavailable: [], decisions: []}),
    do: [shortcut_row([{"SPC a a", "Tasks", :key, :agent_tasks}, close_shortcut()])]

  defp shortcuts(%TaskReview{pending: [], unavailable: [], decisions: [_ | _]}),
    do: [shortcut_row([{"↩", "Reply to Minga", :key, :task_review_jump}, close_shortcut()])]

  defp shortcuts(%TaskReview{pending: []}), do: [shortcut_row([close_shortcut()])]

  defp shortcuts(%TaskReview{} = review) do
    decisions = [
      {"y", "Keep", :primary_key, :task_review_keep},
      {"n", "Reject", :primary_key, :task_review_reject}
    ]

    decisions =
      if review.unavailable == [],
        do: decisions ++ [{"Y", "Keep all", :key, :task_review_keep_all}],
        else: decisions

    diff = if review.inline_diff, do: "Hide diff", else: "Diff"
    preview = [{"=", diff, :key, :task_review_diff}]

    preview =
      case TaskReview.selected(review) do
        {_, _, {_, _}, _, _} -> preview ++ [{"↩", "Go to", :key, :task_review_jump}]
        _ -> preview
      end

    navigation =
      case review.pending do
        [_, _ | _] ->
          [
            shortcut_row([
              {"]h", "Next", :key, :task_review_next},
              {"[h", "Prev", :key, :task_review_previous}
            ])
          ]

        [_] ->
          []
      end

    [shortcut_row(decisions), shortcut_row(preview ++ [close_shortcut()]) | navigation]
  end

  @spec close_shortcut() :: shortcut()
  defp close_shortcut, do: {"q", "Close", :key, :task_review_close}

  @spec shortcut_row([shortcut()]) :: row()
  defp shortcut_row(shortcuts) do
    parts =
      Enum.flat_map(shortcuts, fn {key, label, role, command} ->
        action = {:command, command}
        label_role = if role == :primary_key, do: :primary_action, else: :action
        [{"  ", :plain}, {key, role, action}, {" " <> label, label_role, action}]
      end)

    {parts, false, nil}
  end

  @spec pending_rows(TaskReview.t(), [[TaskReview.entry()]]) :: [row()]
  defp pending_rows(_review, []), do: []

  defp pending_rows(review, files) do
    [blank(), row("Unreviewed", :section) | Enum.flat_map(files, &file_rows(&1, review))]
  end

  @spec file_rows([TaskReview.entry()], TaskReview.t()) :: [row()]
  defp file_rows([{_, path, _, _, _} | _] = file, review) do
    count = length(file)

    file_row = row(display_path(path, review.root), :file)

    changes =
      file
      |> Stream.with_index(1)
      |> Enum.flat_map(fn {entry, index} -> change_rows(entry, review, index == count) end)

    [file_row | changes]
  end

  @spec change_rows(TaskReview.entry(), TaskReview.t(), boolean()) :: [row()]
  defp change_rows({key, _, position, _, detail}, review, last?) do
    branch = if last?, do: "    └─ ", else: "    ├─ "
    selected? = key == review.selected
    marker = if selected?, do: "› ", else: "  "
    role = if selected?, do: :current, else: :plain

    location =
      case position do
        {line, col} -> [{"L#{line + 1}:#{col + 1}", :position}, {"  ", :plain}]
        nil -> []
      end

    parts = [{branch, :meta}, {marker, role}] ++ location ++ [{describe_change(detail), role}]
    action = {:select, key}
    change = {Enum.map(parts, fn {text, role} -> {text, role, action} end), selected?, nil}

    preview =
      case review.inline_diff do
        {^key, diff} -> Enum.map(diff, &diff_row/1)
        _ -> []
      end

    [change | preview]
  end

  @spec describe_change(Minga.Buffer.Process.task_review_detail()) :: String.t()
  defp describe_change(:deletion), do: "Removed text"
  defp describe_change(:unlocated), do: "No visible location"

  defp describe_change({:snippet, sample}) do
    text =
      sample
      |> :binary.split("\n", [:global, :trim_all])
      |> Enum.find_value("", fn line ->
        case one_line(line) do
          "" -> nil
          text -> text
        end
      end)

    case Unicode.truncate_display_width(text, 20) do
      "" -> "Whitespace change"
      ^text -> text
      clipped -> clipped <> "…"
    end
  end

  @spec diff_row(TaskReview.diff_line()) :: row()
  defp diff_row({:added, text}), do: diff_row("+ ", text, :added)
  defp diff_row({:removed, text}), do: diff_row("- ", text, :removed)
  defp diff_row({:hunk, text}), do: row("@@ " <> text, :hunk, nil, false, "       ")
  defp diff_row({:note, text}), do: row(text, :hunk, nil, false, "       ")

  @spec diff_row(String.t(), String.t(), :added | :removed) :: row()
  defp diff_row(sign, text, role),
    do: {[{"       ", :plain}, {sign, role}, {text, :diff_code}], false, nil}

  @spec unavailable_rows(TaskReview.t()) :: [row()]
  defp unavailable_rows(%TaskReview{unavailable: []}), do: []

  defp unavailable_rows(%TaskReview{unavailable: paths, root: root}) do
    [
      blank(),
      row("History unavailable · #{count(length(paths), "file")}", :section)
      | Enum.map(paths, &row("  " <> display_path(&1, root), :file))
    ]
  end

  @spec decision_rows(TaskReview.t(), String.t(), 1 | 2) :: [row()]
  defp decision_rows(review, label, index) do
    rows =
      for {path, _, _} = decision <- review.decisions,
          number = elem(decision, index),
          number > 0 do
        {[
           {"  " <> display_path(path, review.root), :file},
           {" · #{count(number, "change")}", :meta}
         ], false, nil}
      end

    case rows do
      [] -> []
      [_ | _] -> [blank(), row(label, :section) | rows]
    end
  end

  @spec blank(band() | nil) :: row()
  defp blank(band \\ nil), do: {[], false, band}

  @spec row(String.t(), role(), band() | nil, boolean(), String.t()) :: row()
  defp row(text, role, band \\ nil, cursor? \\ false, indent \\ "  "),
    do: {[{indent, :plain}, {text, role}], cursor?, band}

  @spec count(non_neg_integer(), String.t()) :: String.t()
  defp count(1, noun), do: "1 #{noun}"
  defp count(number, noun), do: "#{number} #{noun}s"

  @spec display_path(Path.t(), Path.t() | nil) :: String.t()
  defp display_path(path, nil), do: path |> Path.basename() |> one_line()
  defp display_path(path, root), do: path |> Path.relative_to(root) |> one_line()

  @spec one_line(String.t()) :: String.t()
  defp one_line(text), do: text |> String.replace(~r/[\x00-\x1F\x7F]+/, " ") |> String.trim()

  @typep emission ::
           {non_neg_integer(), non_neg_integer(), [span()], targets(),
            %{non_neg_integer() => band()}}
  @typep row_emission ::
           {non_neg_integer(), non_neg_integer(), [span()],
            [{non_neg_integer(), pos_integer(), action()}]}

  @spec emit_row(row(), emission()) :: {iodata(), emission()}
  defp emit_row({parts, cursor?, band}, {line, cursor, spans, targets, bands}) do
    {text, {_, _, spans, hits}} =
      Enum.map_reduce(parts, {0, 0, spans, []}, fn part, acc -> emit_part(part, acc, line) end)

    targets = if hits == [], do: targets, else: Map.put(targets, line, hits)
    bands = if band, do: Map.put(bands, line, band), else: bands
    {[text, "\n"], {line + 1, if(cursor?, do: line, else: cursor), spans, targets, bands}}
  end

  @spec emit_part(part(), row_emission(), non_neg_integer()) :: {String.t(), row_emission()}
  defp emit_part({text, role, action}, {byte, col, spans, hits}, line) do
    last_byte = byte + byte_size(text)
    emit_part({text, role}, {byte, col, spans, [{byte, last_byte, action} | hits]}, line)
  end

  defp emit_part({text, role}, {byte, col, spans, hits}, line) do
    last_col = col + String.length(text)

    spans =
      if role != :plain and col < last_col,
        do: [{line, col, last_col, role} | spans],
        else: spans

    {text, {byte + byte_size(text), last_col, spans, hits}}
  end

  @spec faces(Theme.t()) :: %{optional(role()) => Face.t()}
  defp faces(theme) do
    fg = theme.editor.fg
    header_fg = theme.popup.fg

    %{
      heading: %Face{name: "task_review.heading", fg: header_fg},
      title: %Face{name: "task_review.title", fg: header_fg, bold: true},
      header_meta: %Face{name: "task_review.header_meta", fg: header_fg},
      meta: %Face{name: "task_review.meta", fg: fg},
      section: %Face{name: "task_review.section", fg: fg, bold: true},
      file: %Face{name: "task_review.file", fg: fg, bold: true},
      done: %Face{name: "task_review.done", fg: header_fg, bold: true},
      blocked: %Face{name: "task_review.blocked", fg: header_fg, bold: true},
      key: %Face{name: "task_review.key", fg: fg, bold: true},
      primary_key: %Face{name: "task_review.primary_key", fg: fg, bold: true, italic: true},
      action: %Face{name: "task_review.action", fg: fg},
      primary_action: %Face{name: "task_review.primary_action", fg: fg, bold: true},
      position: %Face{name: "task_review.position", fg: fg, italic: true},
      current: %Face{name: "task_review.current", fg: fg, bold: true},
      hunk: %Face{name: "task_review.diff.hunk", fg: fg, bold: true},
      added: %Face{name: "task_review.diff.added_sign", fg: theme.git.added_fg, bold: true},
      removed: %Face{name: "task_review.diff.removed_sign", fg: theme.git.deleted_fg, bold: true},
      diff_code: %Face{name: "task_review.diff.code", fg: fg}
    }
  end
end
