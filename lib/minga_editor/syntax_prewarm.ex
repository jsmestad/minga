defmodule MingaEditor.SyntaxPrewarm do
  @moduledoc """
  Prepares the project's most common languages in every parser program, off the Editor process.

  A parser program compiles a language's queries the first time a buffer of it arrives, which delays that buffer's
  first colors (65 ms for Elixir). When the project's file list is known, this effect counts the files of each language
  that has a grammar and asks every worker to prepare the most common ones (`Minga.Parser.Manager.prepare_languages/2`),
  so the first file of each opens without waiting. A worker that has a language already sends nothing.
  """

  @behaviour MingaEditor.Effect

  alias Minga.Language.Filetype
  alias Minga.Language.Grammar
  alias Minga.Parser.Manager, as: ParserManager
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.Policy
  alias MingaEditor.Effect.Request
  alias MingaEditor.State, as: EditorState

  @resource :syntax_prewarm
  @default_limit 3

  @enforce_keys [:project_server, :parser_manager]
  defstruct [:project_server, :parser_manager, limit: @default_limit]

  @type t :: %__MODULE__{
          project_server: GenServer.server(),
          parser_manager: GenServer.server(),
          limit: pos_integer()
        }

  @doc "Builds one coalescing request: a burst of project rebuilds prepares once."
  @spec request(GenServer.server(), GenServer.server(), keyword()) :: Request.t()
  def request(project_server, parser_manager, opts \\ []) do
    effect = %__MODULE__{
      project_server: project_server,
      parser_manager: parser_manager,
      limit: Keyword.get(opts, :limit, @default_limit)
    }

    Request.new(effect, @resource, Policy.coalescing(1))
  end

  @impl true
  @spec run(t()) :: {:ok, [String.t()]} | {:error, term()}
  def run(%__MODULE__{} = effect) do
    languages =
      effect.project_server
      |> Minga.Project.files()
      |> most_common_languages(effect.limit)

    :ok = ParserManager.prepare_languages(languages, effect.parser_manager)
    {:ok, languages}
  catch
    :exit, reason -> {:error, reason}
  end

  @doc "Returns the `limit` languages with a grammar that most of `paths` are written in, most common first."
  @spec most_common_languages([String.t()], pos_integer()) :: [String.t()]
  def most_common_languages(paths, limit)
      when is_list(paths) and is_integer(limit) and limit > 0 do
    paths
    |> Filetype.detect_all()
    |> Enum.frequencies()
    |> Enum.reduce(%{}, fn {filetype, files}, counts ->
      case Grammar.language_for_filetype(filetype) do
        {:ok, language} -> Map.update(counts, language, files, &(&1 + files))
        _none -> counts
      end
    end)
    |> Enum.sort_by(fn {language, count} -> {-count, language} end)
    |> Enum.take(limit)
    |> Enum.map(&elem(&1, 0))
  end

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(%EditorState{} = state, %Outcome{} = outcome), do: {state, outcome}

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{}), do: false
end
