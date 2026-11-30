defmodule Minga.Parser.Budgets do
  @moduledoc """
  The time budgets `Minga.Parser.Manager` gives the parser's work (#4476).

  The parser stops a parse or a query that runs past its budget and answers `budget_exceeded` instead of the work's results, so one file whose text makes tree-sitter slow costs that file its syntax colors, not every buffer's parsing. The manager turns that file's syntax off until it is registered again or the parser is restarted by hand (`Minga.Parser.BufferRegistration`), and answers a stopped request `nil` without remembering it. The parser only enforces a budget; the manager chooses it, sends it with the unit of work it covers, and decides what an exceeded budget means.

    * `parse_ms` covers a buffer's parse: the parse and every query it runs (highlights, injected languages, folds).
    * `request_ms` covers one request that runs a query over the document: indent, text objects, motion targets and symbols. It is below the 2 second wait of the editor's requests, so the caller gets `nil` before it gives up.
    * `snippet_ms` covers one snippet highlight, such as a hover's code block.

  A budget of 0 sends no budget, so that work runs without a limit.

  A budget is never clamped. Raising one raises the stall deadline of the work it covers with it: each unit's stall timer fires at the manager's stall timeout (10 seconds) or at its budget plus `Minga.Parser.InFlight.stall_margin_ms/0` (5 seconds), whichever is later, so the stall timer, the backstop for work no budget can stop, never kills a parser that is still inside a budget.

  ## The defaults

  Measured cold (a full parse with every query, `ReleaseSafe`, on an Apple M-series laptop), the slowest human-written files take 42 ms (`go_7000` from `bench/highlight_pipeline.exs`), 64 ms (`elixir_7000`), 114 ms (`lib/minga_agent/session.ex`, 12,190 lines) and 129 ms (`markdown_7000`, with its injected languages). Requests on those files take 5 to 22 ms. The parse budget of 2 seconds is 15 times the slowest of them, so a machine several times slower stays well inside it. It is kept near the editor's 2 second request wait: a parse that holds the parser much longer would time out another buffer's waiting requests behind it.

  ## What it costs large files

  At the measured rates (about 1.6 MB a second for Markdown and 4 to 5 MB a second for code, with every query), the 2 second default shows a file above roughly 3 MB of Markdown or 8 MB of code, less on a loaded machine, without syntax highlighting. Before budgets such a file was highlighted after blocking every buffer's parsing for seconds on each edit, and one past 10 seconds was killed by the stall timer. Files above `:max_file_size` (10 MB by default) are not opened into a buffer at all; the vendored 29.7 MB and 41.6 MB grammar tables (`c_sharp/src/parser.c` at 5.7 seconds, `sql/src/parser.c` at 17.7 seconds) are only reachable with a larger limit, and then lose highlighting at the budget.

  To highlight larger files, raise the budget with the manager's start options (`:parse_budget_ms`, `:request_budget_ms`, `:snippet_budget_ms`) or the `:parser_budgets` application setting, a keyword list with the same keys: `config :minga, parser_budgets: [parse_budget_ms: 5_000]`.
  """

  alias Minga.Parser.Protocol

  @default_parse_ms 2_000
  @default_request_ms 1_000
  @default_snippet_ms 1_000
  @max_ms 0xFFFFFFFF

  @typedoc "Milliseconds of wall-clock time; 0 means no limit."
  @type milliseconds :: non_neg_integer()

  @typedoc "A budget setting: `:parse_budget_ms`, `:request_budget_ms` or `:snippet_budget_ms`."
  @type opt ::
          {:parse_budget_ms, milliseconds()}
          | {:request_budget_ms, milliseconds()}
          | {:snippet_budget_ms, milliseconds()}

  defstruct parse_ms: @default_parse_ms,
            request_ms: @default_request_ms,
            snippet_ms: @default_snippet_ms

  @type t :: %__MODULE__{
          parse_ms: milliseconds(),
          request_ms: milliseconds(),
          snippet_ms: milliseconds()
        }

  @doc """
  Builds the budgets from the manager's start options, then `configured` (by default the `:parser_budgets` application setting), then the defaults.

  Raises `ArgumentError` for a budget that is not a number of milliseconds from 0 to 4,294,967,295.
  """
  @spec new(keyword(), keyword()) :: t()
  def new(opts \\ [], configured \\ Application.get_env(:minga, :parser_budgets, []))
      when is_list(opts) and is_list(configured) do
    %__MODULE__{
      parse_ms: setting(opts, configured, :parse_budget_ms, @default_parse_ms),
      request_ms: setting(opts, configured, :request_budget_ms, @default_request_ms),
      snippet_ms: setting(opts, configured, :snippet_budget_ms, @default_snippet_ms)
    }
  end

  @doc """
  Returns `command` preceded by the set_budget that limits it to `milliseconds`, or `command` alone for 0.

  A budget covers the rest of its frame, so the commands before it in a unit, such as language setup, are not counted.
  """
  @spec limit(milliseconds(), binary()) :: [binary()]
  def limit(0, command) when is_binary(command), do: [command]

  def limit(milliseconds, command) when is_integer(milliseconds) and is_binary(command),
    do: [Protocol.encode_set_budget(milliseconds), command]

  @doc "Formats a budget for a message, such as `2 seconds` or `1.5 seconds`."
  @spec describe(milliseconds()) :: String.t()
  def describe(1_000), do: "1 second"

  def describe(milliseconds) when rem(milliseconds, 1_000) == 0,
    do: "#{div(milliseconds, 1_000)} seconds"

  def describe(milliseconds), do: "#{milliseconds / 1_000} seconds"

  @spec setting(keyword(), keyword(), atom(), milliseconds()) :: milliseconds()
  defp setting(opts, configured, key, default) do
    case Keyword.get_lazy(opts, key, fn -> Keyword.get(configured, key, default) end) do
      milliseconds
      when is_integer(milliseconds) and milliseconds >= 0 and milliseconds <= @max_ms ->
        milliseconds

      other ->
        raise ArgumentError,
              "#{key} must be a number of milliseconds from 0 to #{@max_ms}, got: #{inspect(other)}"
    end
  end
end
