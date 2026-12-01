defmodule MingaEditor.UI.Panel.MessageStore do
  @moduledoc """
  Per-editor bounded output history. Rendered rows contain no actionable paths;
  source targets are retained separately and evicted with their owning row.

  At admission each display row is limited to 8 KiB of UTF-8 text, including
  an ellipsis if shortened. All 1,000 rows together use less than 8 MiB of
  text, leaving room for the rest of a 64 MiB frontend frame.
  This limit does not change the independently managed raw `*Messages*` archive.
  """

  alias Minga.RenderModel.UI.OutputDrawer

  @max_entries 1000
  @max_row_bytes 8_192
  @ellipsis "…"
  @prefix_bytes @max_row_bytes - byte_size(@ellipsis)

  @type level :: :debug | :info | :warning | :error

  @type subsystem ::
          :editor | :lsp | :parser | :git | :render | :agent | :zig | :gui

  @type stream_instance :: 1..0xFFFF_FFFF

  @type t :: %__MODULE__{
          rows: OutputDrawer.rows(),
          sources: %{optional(pos_integer()) => String.t()},
          next_id: pos_integer(),
          stream_instance: 0 | stream_instance()
        }

  defstruct rows: :gb_trees.empty(), sources: %{}, next_id: 1, stream_instance: 0

  @doc "Creates a message stream with a producer-assigned restart instance."
  @spec new() :: t()
  def new do
    # Construct the opaque tree at runtime instead of copying the literal struct default.
    %__MODULE__{rows: :gb_trees.empty(), stream_instance: next_stream_instance()}
  end

  @doc "Ensures a raw struct has a producer-assigned restart instance."
  @spec ensure_stream_instance(t()) :: t()
  def ensure_stream_instance(%__MODULE__{stream_instance: instance} = store)
      when instance in 1..0xFFFF_FFFF do
    store
  end

  def ensure_stream_instance(%__MODULE__{} = store) do
    %{store | stream_instance: next_stream_instance()}
  end

  @doc "Appends a structured row and evicts the oldest at the #{@max_entries} row cap."
  @spec append(t(), String.t(), level(), subsystem(), String.t() | nil, DateTime.t() | nil) :: t()
  def append(store, text, level \\ :info, subsystem \\ :editor, source \\ nil, occurred_at \\ nil)

  def append(%__MODULE__{} = store, text, level, subsystem, source, occurred_at) do
    store = ensure_stream_instance(store)
    id = store.next_id

    row = %{
      id: id,
      level: level_byte(level),
      subsystem: subsystem_byte(subsystem),
      ts_secs: seconds_after_midnight(occurred_at),
      has_source: is_binary(source),
      text: display_text(text)
    }

    rows = :gb_trees.insert(id, row, store.rows)
    sources = if source, do: Map.put(store.sources, id, source), else: store.sources
    {rows, sources} = evict(rows, sources, id - @max_entries)
    %{store | rows: rows, sources: sources, next_id: id + 1}
  end

  @spec display_text(binary()) :: String.t()
  defp display_text(text) when byte_size(text) <= @max_row_bytes do
    cond do
      not String.valid?(text) -> text |> String.replace_invalid() |> display_text()
      :binary.referenced_byte_size(text) > @max_row_bytes -> :binary.copy(text)
      true -> text
    end
  end

  defp display_text(text) do
    prefix = String.byte_slice(text, 0, @prefix_bytes)

    prefix =
      if String.valid?(prefix),
        do: prefix,
        else: prefix |> String.replace_invalid() |> String.byte_slice(0, @prefix_bytes)

    IO.iodata_to_binary([prefix, @ellipsis])
  end

  @doc "Returns the oldest retained row ID (of any level/subsystem), or zero."
  @spec first_retained_id(t()) :: non_neg_integer()
  def first_retained_id(%__MODULE__{next_id: 1}), do: 0
  def first_retained_id(%__MODULE__{next_id: id}), do: max(1, id - @max_entries)

  @doc "Fetches a retained source-free row by identity."
  @spec row(t(), pos_integer()) :: :none | {:value, OutputDrawer.row()}
  def row(%__MODULE__{rows: rows}, id), do: :gb_trees.lookup(id, rows)

  @doc "Returns the privately captured source for this retained row."
  @spec source(t(), pos_integer()) :: String.t() | nil
  def source(%__MODULE__{sources: sources}, id), do: Map.get(sources, id)

  @spec evict(OutputDrawer.rows(), %{optional(pos_integer()) => String.t()}, integer()) ::
          {OutputDrawer.rows(), %{optional(pos_integer()) => String.t()}}
  defp evict(rows, sources, id) when id > 0,
    do: {:gb_trees.delete(id, rows), Map.delete(sources, id)}

  defp evict(rows, sources, _id), do: {rows, sources}

  @spec seconds_after_midnight(DateTime.t() | nil) :: 0..86_399
  defp seconds_after_midnight(nil), do: Integer.mod(System.os_time(:second), 86_400)

  defp seconds_after_midnight(%DateTime{} = occurred_at),
    do: Integer.mod(DateTime.to_unix(occurred_at), 86_400)

  @doc "Parse level and subsystem from a log message text prefix."
  @spec parse_prefix(String.t()) :: {level(), subsystem(), String.t()}
  def parse_prefix("[debug] " <> rest), do: envelope(:debug, rest)
  def parse_prefix("[info] " <> rest), do: envelope(:info, rest)
  def parse_prefix("[warning] " <> rest), do: envelope(:warning, rest)
  def parse_prefix("[error] " <> rest), do: envelope(:error, rest)
  def parse_prefix("[port/debug] " <> rest), do: envelope(:debug, rest)
  def parse_prefix("[port/info] " <> rest), do: envelope(:info, rest)
  def parse_prefix("[port/warning] " <> rest), do: envelope(:warning, rest)
  def parse_prefix("[port/error] " <> rest), do: envelope(:error, rest)

  def parse_prefix(text) do
    cond_parse(text)
  end

  @spec envelope(level(), String.t()) :: {level(), subsystem(), String.t()}
  defp envelope(level, text) do
    {_level, subsystem, clean_text} = cond_parse(text)
    {level, subsystem, clean_text}
  end

  # ── Prefix parsing (multi-clause instead of cond) ──

  @spec cond_parse(String.t()) :: {level(), subsystem(), String.t()}
  defp cond_parse("[ZIG/err] " <> rest), do: {:error, :zig, rest}
  defp cond_parse("[ZIG/error] " <> rest), do: {:error, :zig, rest}
  defp cond_parse("[ZIG/warning] " <> rest), do: {:warning, :zig, rest}
  defp cond_parse("[ZIG/warn] " <> rest), do: {:warning, :zig, rest}
  defp cond_parse("[ZIG/info] " <> rest), do: {:info, :zig, rest}
  defp cond_parse("[ZIG/debug] " <> rest), do: {:debug, :zig, rest}
  defp cond_parse("[GUI/err] " <> rest), do: {:error, :gui, rest}
  defp cond_parse("[GUI/warn] " <> rest), do: {:warning, :gui, rest}
  defp cond_parse("[GUI/error] " <> rest), do: {:error, :gui, rest}
  defp cond_parse("[GUI/warning] " <> rest), do: {:warning, :gui, rest}
  defp cond_parse("[GUI/info] " <> rest), do: {:info, :gui, rest}
  defp cond_parse("[GUI/debug] " <> rest), do: {:debug, :gui, rest}
  defp cond_parse("[PARSER/err] " <> rest), do: {:error, :parser, rest}
  defp cond_parse("[PARSER/warn] " <> rest), do: {:warning, :parser, rest}
  defp cond_parse("[PARSER/info] " <> rest), do: {:info, :parser, rest}
  defp cond_parse("[PARSER/error] " <> rest), do: {:error, :parser, rest}
  defp cond_parse("[PARSER/warning] " <> rest), do: {:warning, :parser, rest}
  defp cond_parse("[PARSER/debug] " <> rest), do: {:debug, :parser, rest}
  defp cond_parse("[editor/" <> rest), do: parse_level(rest, :editor)
  defp cond_parse("[lsp/" <> rest), do: parse_level(rest, :lsp)
  defp cond_parse("[git/" <> rest), do: parse_level(rest, :git)
  defp cond_parse("[render/" <> rest), do: parse_level(rest, :render)
  defp cond_parse("[agent/" <> rest), do: parse_level(rest, :agent)
  defp cond_parse("[git] " <> rest), do: {:info, :git, rest}
  defp cond_parse("[LSP] " <> rest), do: {:info, :lsp, rest}

  defp cond_parse("[render:" <> _ = text) do
    {:debug, :render, text}
  end

  defp cond_parse("[agent] " <> rest), do: {:info, :agent, rest}

  defp cond_parse(text), do: {:info, :editor, text}

  @spec parse_level(String.t(), subsystem()) :: {level(), subsystem(), String.t()}
  defp parse_level("debug] " <> rest, subsystem), do: {:debug, subsystem, rest}
  defp parse_level("info] " <> rest, subsystem), do: {:info, subsystem, rest}
  defp parse_level("warning] " <> rest, subsystem), do: {:warning, subsystem, rest}
  defp parse_level("error] " <> rest, subsystem), do: {:error, subsystem, rest}
  defp parse_level(rest, subsystem), do: {:info, subsystem, rest}

  # ── Protocol encoding helpers ──

  @doc "Level byte for protocol encoding."
  @spec level_byte(level()) :: non_neg_integer()
  def level_byte(:debug), do: 0
  def level_byte(:info), do: 1
  def level_byte(:warning), do: 2
  def level_byte(:error), do: 3

  @doc "Subsystem byte for protocol encoding."
  @spec subsystem_byte(subsystem()) :: non_neg_integer()
  def subsystem_byte(:editor), do: 0
  def subsystem_byte(:lsp), do: 1
  def subsystem_byte(:parser), do: 2
  def subsystem_byte(:git), do: 3
  def subsystem_byte(:render), do: 4
  def subsystem_byte(:agent), do: 5
  def subsystem_byte(:zig), do: 6
  def subsystem_byte(:gui), do: 7

  @spec next_stream_instance() :: stream_instance()
  defp next_stream_instance do
    normalize_stream_instance(System.unique_integer([:monotonic, :positive]))
  end

  @spec normalize_stream_instance(pos_integer()) :: stream_instance()
  defp normalize_stream_instance(instance) do
    rem(instance - 1, 0xFFFF_FFFF) + 1
  end
end
