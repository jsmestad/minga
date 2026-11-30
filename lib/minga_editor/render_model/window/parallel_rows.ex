defmodule MingaEditor.RenderModel.Window.ParallelRows do
  @moduledoc """
  Builds a document's rows in contiguous chunks on every scheduler.

  Composing a resident store's rows is independent per line once each line knows its buffer line and byte offset, so a
  full rebuild of a large document can split its lines into runs and build them at once. This module owns the split:
  each chunk gets the buffer line and byte offset where it starts, the chunks run concurrently, and their results come
  back in document order. A 7,000-line document's colored rebuild takes about a quarter of the time on eight schedulers.
  """

  @typedoc "One chunk of lines with the buffer line and byte offset its first line starts at."
  @type chunk :: {[String.t()], non_neg_integer(), non_neg_integer()}

  @doc """
  Splits `lines` into chunks and returns `fun`'s result for each, in document order.

  Lines are separated by one newline byte, so each chunk's byte offset is `first_byte` plus the bytes and newlines of
  the lines before it. Chunks hold at least `min_chunk` lines, and there are no more than schedulers online.
  """
  @spec map_chunks([String.t()], non_neg_integer(), non_neg_integer(), pos_integer(), (chunk() ->
                                                                                         result)) ::
          [result]
        when result: term()
  def map_chunks(lines, first_line, first_byte, min_chunk, fun)
      when is_list(lines) and is_integer(first_line) and is_integer(first_byte) and min_chunk > 0 do
    workers = System.schedulers_online()

    lines
    |> chunks(first_line, first_byte, max(div(length(lines) + workers - 1, workers), min_chunk))
    |> Task.async_stream(fun, ordered: true, max_concurrency: workers, timeout: :infinity)
    |> Enum.map(fn {:ok, result} -> result end)
  end

  @doc "Splits `lines` into chunks of `size` lines, each with the buffer line and byte offset its first line starts at."
  @spec chunks([String.t()], non_neg_integer(), non_neg_integer(), pos_integer()) :: [chunk()]
  def chunks(lines, first_line, first_byte, size) when size > 0 do
    {chunks, _next} =
      lines
      |> Enum.chunk_every(size)
      |> Enum.map_reduce({first_line, first_byte}, fn chunk, {line, byte} ->
        bytes = Enum.reduce(chunk, 0, fn text, acc -> acc + byte_size(text) + 1 end)
        {{chunk, line, byte}, {line + length(chunk), byte + bytes}}
      end)

    chunks
  end
end
