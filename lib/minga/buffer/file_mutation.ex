defmodule Minga.Buffer.FileMutation do
  @moduledoc """
  Prepares one revision-checked file mutation without side effects.

  Exact replacements run in order against prepared content. Each nonempty old text must occur exactly once, including overlapping occurrences. An empty old text appends its new text at the end of the prepared content; when that content is nonempty, does not end with a newline, and the new text does not start with one, a single `"\\n"` separates them so the appended text starts on its own line. An append with empty new text is rejected as `:empty_edit`. A later replacement cannot touch bytes inserted by an earlier replacement. Failure reports the one-based edit index and discards the complete preparation.
  """

  @type operation ::
          {:edit, [{String.t(), String.t()}]}
          | {:replace_ranges, [replacement()]}
          | {:replace, String.t()}
          | {:create, String.t()}
          | :delete
  @type expectation :: String.t() | :absent
  @type identity :: {atom(), String.t()}
  @type source :: {:ok, binary()} | {:error, term()}
  @typedoc "A write entry and its backing file; for a symlink unlink these differ."
  @type destination :: {entry :: String.t(), backing :: String.t()}
  @type target_phase :: :admit | :recheck
  @type target ::
          {destination(), (String.t(), target_phase() -> {:ok, destination()} | {:error, term()})}
  @type replacement ::
          {start_byte :: non_neg_integer(), length :: non_neg_integer(), text :: binary()}
  @typedoc "An accepted replacement in the byte coordinates it was applied to."
  @type splice :: {start_byte :: non_neg_integer(), removed :: binary(), inserted :: binary()}

  @typedoc "Splices in undo order; positioned splices retain the writer's exact byte offsets."
  @type geometry :: [splice()] | {:positioned, [splice()]} | :whole

  @type preparation :: {:ok, binary() | :deleted, geometry()} | {:error, term()}

  @typep touched :: [{non_neg_integer(), non_neg_integer()}]

  @doc "Returns the existing full-source read revision token for these bytes and owner generation."
  @spec revision(binary(), non_neg_integer() | nil, identity()) :: String.t()
  def revision(content, generation, {kind, id}) do
    size = byte_size(content)

    digest(
      JSON.encode!([
        1,
        Atom.to_string(kind),
        id,
        "full",
        "bytes",
        0,
        size,
        size,
        generation,
        digest(content)
      ])
    )
  end

  @doc "Validates the writer's revision and prepares the bytes and exact geometry of the complete mutation."
  @spec prepare(source(), non_neg_integer() | nil, identity(), expectation(), operation()) ::
          preparation()
  def prepare({:error, :enoent}, _generation, _identity, :absent, {:create, content})
      when is_binary(content),
      do: prepare_whole(content)

  def prepare({:ok, _content}, _generation, _identity, :absent, {:create, _new}),
    do: {:error, :already_exists}

  def prepare({:error, reason}, _generation, _identity, _expected, _operation),
    do: {:error, reason}

  def prepare({:ok, content}, generation, identity, expected, operation)
      when is_binary(expected) do
    if revision(content, generation, identity) == expected do
      prepare_operation(content, operation)
    else
      {:error, :stale_revision}
    end
  end

  def prepare(_source, _generation, _identity, _expected, _operation),
    do: {:error, :revision_required}

  @doc """
  Prepares an operation the writer's revision already validated against `read` again, against the text the owner holds `now`.

  The owner calls this when its text changed after the revision check, for example when it reloaded a file that changed on disk. An `{:edit, pairs}` operation applies when each old text still matches exactly once in the new text. A whole-file operation (`{:replace, text}`, `{:create, text}`, `:delete`) applies only when the text is still the text the writer read, and is otherwise `:stale_revision`.
  """
  @spec rebase(source(), source(), operation()) :: preparation()
  def rebase(_read, {:ok, content}, {:edit, _edits} = operation),
    do: prepare_operation(content, operation)

  def rebase(_read, {:error, reason}, {:edit, _edits}), do: {:error, reason}

  def rebase({:error, :enoent}, {:error, :enoent}, {:create, content}) when is_binary(content),
    do: prepare_whole(content)

  def rebase({:ok, _read}, {:error, :enoent}, _operation), do: {:error, :enoent}
  def rebase({:error, :enoent}, {:ok, _now}, {:create, _content}), do: {:error, :already_exists}

  def rebase({:ok, same}, {:ok, same}, operation), do: prepare_operation(same, operation)

  def rebase(_read, _now, _operation), do: {:error, :stale_revision}

  @spec prepare_operation(binary(), operation()) :: preparation()
  defp prepare_operation(_content, {:replace, replacement}) when is_binary(replacement),
    do: prepare_whole(replacement)

  defp prepare_operation(_content, :delete), do: {:ok, :deleted, :whole}

  defp prepare_operation(content, {:edit, [_ | _] = edits}),
    do: prepare_edits(content, edits, 1, [], [])

  defp prepare_operation(content, {:replace_ranges, replacements}) when is_list(replacements) do
    size = byte_size(content)

    with {:ok, end_byte, chunks, splices} <-
           prepare_ranges(replacements, content, size, 0, [], []) do
      suffix = binary_part(content, end_byte, size - end_byte)

      {:ok, [suffix | chunks] |> Enum.reverse() |> :erlang.iolist_to_binary(),
       {:positioned, Enum.reverse(splices)}}
    end
  end

  defp prepare_operation(_content, _operation), do: {:error, :invalid_operation}

  # Positions are in the same source, sorted from the start. The edits can be
  # applied from the end without moving any earlier offset, so undo runs in
  # that original ascending order, including equal-position inserts.
  @spec prepare_ranges(
          [replacement()],
          binary(),
          non_neg_integer(),
          non_neg_integer(),
          iodata(),
          [splice()]
        ) ::
          {:ok, non_neg_integer(), iodata(), [splice()]}
          | {:error, :invalid_text | :invalid_range}
  defp prepare_ranges([], _content, _size, cursor, chunks, splices),
    do: {:ok, cursor, chunks, splices}

  defp prepare_ranges([{start, length, text} | rest], content, size, cursor, chunks, splices)
       when is_integer(start) and start >= cursor and is_integer(length) and length >= 0 and
              start + length <= size and is_binary(text) do
    with {:ok, _} <- validate_content(text),
         {:ok, removed, untouched} <- split_utf8_range(content, cursor, start, length) do
      splices = if removed == text, do: splices, else: [{start, removed, text} | splices]
      prepare_ranges(rest, content, size, start + length, [text, untouched | chunks], splices)
    end
  end

  defp prepare_ranges(_, _content, _size, _cursor, _chunks, _splices),
    do: {:error, :invalid_range}

  @spec split_utf8_range(binary(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          {:ok, binary(), binary()} | {:error, :invalid_range}
  defp split_utf8_range(content, cursor, start, length) do
    removed = binary_part(content, start, length)
    untouched = binary_part(content, cursor, start - cursor)

    if String.valid?(removed) and String.valid?(untouched),
      do: {:ok, removed, untouched},
      else: {:error, :invalid_range}
  end

  @spec prepare_edits(binary(), list(), pos_integer(), touched(), [splice()]) :: preparation()
  defp prepare_edits(content, [], _index, _touched, splices), do: {:ok, content, splices}

  defp prepare_edits(_content, [{"", ""} | _rest], index, _touched, _splices),
    do: {:error, {:edit_failed, index, :empty_edit}}

  defp prepare_edits(content, [{"", new} | rest], index, touched, splices) when is_binary(new) do
    case validate_content(new) do
      {:ok, _} ->
        # The separator is inserted text too: later edits cannot touch it.
        appended = append_separator(content, new) <> new
        start = byte_size(content)
        inserted = {start, byte_size(appended)}

        prepare_edits(content <> appended, rest, index + 1, [inserted | touched], [
          {start, "", appended} | splices
        ])

      {:error, reason} ->
        {:error, {:edit_failed, index, reason}}
    end
  end

  defp prepare_edits(content, [{old, new} | rest], index, touched, splices)
       when is_binary(old) and byte_size(old) > 0 and is_binary(new) do
    with {:ok, _} <- validate_content(old),
         {:ok, _} <- validate_content(new),
         {:ok, start} <- unique_match(content, old),
         :ok <- reject_overlap(touched, start, byte_size(old)) do
      old_size = byte_size(old)

      if old == new do
        prepare_edits(content, rest, index + 1, [{start, old_size} | touched], splices)
      else
        new_size = byte_size(new)
        suffix_start = start + old_size

        prepared =
          :binary.list_to_bin([
            binary_part(content, 0, start),
            new,
            binary_part(content, suffix_start, byte_size(content) - suffix_start)
          ])

        next_touched = [
          {start, new_size} | move_touched(touched, suffix_start, new_size - old_size)
        ]

        prepare_edits(prepared, rest, index + 1, next_touched, [{start, old, new} | splices])
      end
    else
      {:error, reason} -> {:error, {:edit_failed, index, reason}}
    end
  end

  defp prepare_edits(_content, _edits, index, _touched, _splices),
    do: {:error, {:edit_failed, index, :invalid_edit}}

  @spec prepare_whole(binary()) :: preparation()
  defp prepare_whole(content) do
    with {:ok, content} <- validate_content(content), do: {:ok, content, :whole}
  end

  @spec append_separator(binary(), binary()) :: binary()
  defp append_separator("", _new), do: ""
  defp append_separator(_content, "\n" <> _new), do: ""

  defp append_separator(content, _new) do
    if :binary.last(content) == ?\n, do: "", else: "\n"
  end

  @spec unique_match(binary(), binary()) :: {:ok, non_neg_integer()} | {:error, atom()}
  defp unique_match(content, old) do
    case :binary.match(content, old) do
      :nomatch ->
        {:error, :not_found}

      {start, _size} ->
        remaining = byte_size(content) - start - 1

        case :binary.match(content, old, scope: {start + 1, remaining}) do
          :nomatch -> {:ok, start}
          _match -> {:error, :ambiguous_match}
        end
    end
  end

  @spec reject_overlap(touched(), non_neg_integer(), pos_integer()) ::
          :ok | {:error, :overlapping_edit}
  defp reject_overlap(touched, start, size) do
    if Enum.any?(touched, fn {offset, length} ->
         (length == 0 and offset > start and offset < start + size) or
           (length > 0 and start < offset + length and offset < start + size)
       end), do: {:error, :overlapping_edit}, else: :ok
  end

  @spec move_touched(touched(), non_neg_integer(), integer()) :: touched()
  defp move_touched(touched, suffix_start, shift) do
    Enum.map(touched, fn
      {offset, length} when offset >= suffix_start -> {offset + shift, length}
      span -> span
    end)
  end

  @spec validate_content(binary()) :: {:ok, binary()} | {:error, :invalid_text}
  defp validate_content(content) do
    if String.valid?(content) and :binary.match(content, <<0>>) == :nomatch,
      do: {:ok, content},
      else: {:error, :invalid_text}
  end

  @spec digest(binary()) :: String.t()
  defp digest(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)
end
