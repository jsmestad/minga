defmodule MingaEditor.Renderer.SearchHighlight do
  @moduledoc """
  Search match computation, substitute preview, and pattern extraction.

  Match positions are computed here. Rendering is handled by the
  decoration system: search matches become highlight range decorations
  in `ContentHelpers.maybe_update_search_decorations/4`.
  """

  alias Minga.Buffer.RenderSnapshot
  alias Minga.Command.Parser
  alias Minga.Editing.Search.Match
  alias Minga.Mode.SubstituteConfirmState
  alias Minga.Search.IndexGeneration
  alias Minga.Search.IndexOwner
  alias MingaEditor.Renderer.StaleSearchError
  alias MingaEditor.State, as: EditorState

  @typedoc "A search match with buffer position and length."
  @type search_match :: Match.t()

  @typedoc "Internal editor state."
  @type state :: EditorState.t() | MingaEditor.RenderPipeline.Input.t()

  @doc "Applies a live substitute preview to the addressed source lines."
  @spec maybe_substitute_preview(state(), [String.t()], non_neg_integer(), RenderSnapshot.t()) ::
          {[String.t()], [search_match()]}
  def maybe_substitute_preview(
        %{
          workspace: %{
            editing: %{mode: :command, mode_state: %Minga.Mode.CommandState{input: input}}
          }
        } = state,
        lines,
        first_line,
        snapshot
      ) do
    case Parser.substitute_preview(input) do
      {:preview_replacement, range, pattern, replacement, global?} ->
        case preview_bounds(range, state, snapshot) do
          {first, last} ->
            substitute_preview_lines(
              lines,
              first_line,
              {first, last},
              pattern,
              replacement,
              global?
            )

          nil ->
            {lines, []}
        end

      _ ->
        {lines, []}
    end
  end

  def maybe_substitute_preview(_state, lines, _first_line, _snapshot), do: {lines, []}

  @doc "Returns whether temporary text replacements can change source layout."
  @spec substitute_preview?(state()) :: boolean()
  def substitute_preview?(state) do
    case substitute_input(state) do
      nil ->
        false

      input ->
        match?({:preview_replacement, _, _, _, _}, Parser.substitute_preview(input))
    end
  end

  @doc "Computes search matches for the visible line range."
  @spec search_matches_for_lines(state(), [String.t()], non_neg_integer()) :: [search_match()]
  def search_matches_for_lines(state, lines, first_line) do
    search_matches(state, lines, first_line, active_gui_generation(state))
  end

  @doc "Returns search and substitute inputs for resident composition."
  @spec composition_key(state(), non_neg_integer(), non_neg_integer()) :: tuple()
  def composition_key(state, cursor_line, change_sequence),
    do:
      {search_composition_key(state),
       substitute_composition_key(state, cursor_line, change_sequence),
       current_confirm_match(state)}

  @spec search_matches(state(), [String.t()], non_neg_integer(), IndexGeneration.t() | nil) ::
          [search_match()]
  defp search_matches(_state, [], _first_line, _generation), do: []

  defp search_matches(_state, lines, first_line, %IndexGeneration{} = generation) do
    last_line = first_line + length(lines) - 1

    case IndexOwner.matches_in_range(generation, first_line, last_line) do
      {:ok, matches} -> matches
      :stale -> raise StaleSearchError, generation: generation
    end
  end

  defp search_matches(%{workspace: %{search: %{active: true}}}, _lines, _first_line, nil),
    do: []

  defp search_matches(state, lines, first_line, nil) do
    case active_search_query(state) do
      {pattern, opts} -> Minga.Editing.search_all_in_range(lines, pattern, first_line, opts)
      nil -> []
    end
  end

  @spec active_gui_generation(state()) :: IndexGeneration.t() | nil
  defp active_gui_generation(%{
         workspace: %{
           search: %{
             active: true,
             status: :ready,
             generation: %IndexGeneration{} = generation
           }
         }
       }),
       do: generation

  defp active_gui_generation(_state), do: nil

  @spec search_composition_key(state()) :: term()
  defp search_composition_key(%{
         workspace: %{search: %{active: true, query_revision: revision, status: status}}
       }),
       do: {:gui, revision, gui_index_state(status)}

  defp search_composition_key(state), do: {:classic, active_search_query(state)}

  @spec gui_index_state(atom()) :: :ready | :pending
  defp gui_index_state(:ready), do: :ready
  defp gui_index_state(_status), do: :pending

  @spec substitute_input(state()) :: String.t() | nil
  defp substitute_input(%{
         workspace: %{
           editing: %{mode: :command, mode_state: %Minga.Mode.CommandState{input: input}}
         }
       }),
       do: input

  defp substitute_input(_state), do: nil

  @spec substitute_composition_key(state(), non_neg_integer(), non_neg_integer()) :: term()
  defp substitute_composition_key(state, cursor_line, change_sequence) do
    case substitute_input(state) do
      nil ->
        nil

      input ->
        case Parser.substitute_preview(input) do
          {:preview_replacement, :whole_buffer, _, _, _} -> input
          {:preview_replacement, :current_line, _, _, _} -> {input, cursor_line, change_sequence}
          {:preview_replacement, _range, _, _, _} -> {input, change_sequence}
          _ -> input
        end
    end
  end

  @spec preview_bounds(Parser.range(), state(), RenderSnapshot.t()) ::
          {non_neg_integer(), non_neg_integer()} | nil
  defp preview_bounds(:whole_buffer, _state, snapshot), do: {0, snapshot.line_count - 1}

  defp preview_bounds(:current_line, _state, %{cursor: {line, _col}} = snapshot) do
    line = min(line, RenderSnapshot.last_text_line(snapshot))
    {line, line}
  end

  defp preview_bounds(:last_line, _state, snapshot) do
    line = RenderSnapshot.last_text_line(snapshot)
    {line, line}
  end

  defp preview_bounds({:absolute, first, last}, _state, snapshot) do
    if first <= last and last <= RenderSnapshot.last_text_line(snapshot) + 1,
      do: {first - 1, last - 1}
  end

  defp preview_bounds(
         :visual,
         %{
           workspace: %{
             buffers: %{active: buffer},
             editing: %{mode_state: %{visual_lines: {buffer, version, first, last}}}
           }
         },
         %{version: version} = snapshot
       ) do
    last_text_line = RenderSnapshot.last_text_line(snapshot)
    {min(first, last_text_line), min(last, last_text_line)}
  end

  defp preview_bounds(_range, _state, _snapshot), do: nil

  # ── Private helpers ──────────────────────────────────────────────────────────

  @spec substitute_preview_lines(
          [String.t()],
          non_neg_integer(),
          {non_neg_integer(), non_neg_integer()},
          String.t(),
          String.t(),
          boolean()
        ) :: {[String.t()], [search_match()]}
  defp substitute_preview_lines(lines, first_line, {first, last}, pattern, replacement, global?) do
    {new_lines, {_next_line, reversed_matches}} =
      Enum.map_reduce(lines, {first_line, []}, fn line, {line_num, matches} ->
        if line_num >= first and line_num <= last do
          {new_line, _count, spans} =
            Minga.Editing.substitute_line_preview(line, pattern, replacement, global?)

          matches =
            Enum.reduce(spans, matches, fn {col, len}, acc ->
              [Match.new(line_num, col, len) | acc]
            end)

          {new_line, {line_num + 1, matches}}
        else
          {line, {line_num + 1, matches}}
        end
      end)

    {new_lines, Enum.reverse(reversed_matches)}
  end

  @spec active_search_query(state()) :: {String.t(), Minga.Editing.Search.search_opts()} | nil
  defp active_search_query(%{
         workspace: %{
           editing: %{mode: :search, mode_state: %Minga.Mode.SearchState{input: input}}
         }
       })
       when input != "" do
    {input, []}
  end

  defp active_search_query(%{
         workspace: %{
           editing: %{mode: :command, mode_state: %Minga.Mode.CommandState{input: input}}
         }
       }) do
    case Parser.substitute_preview(input) do
      {:preview_pattern, _range, pattern} -> {pattern, []}
      {:preview_replacement, _range, pattern, _replacement, _global?} -> {pattern, []}
      nil -> nil
    end
  end

  defp active_search_query(%{
         workspace: %{
           editing: %{
             mode: :substitute_confirm,
             mode_state: %SubstituteConfirmState{pattern: pattern}
           }
         }
       })
       when pattern != "" do
    {pattern, []}
  end

  defp active_search_query(%{
         workspace: %{last_search_pattern: pattern, last_search_options: opts}
       })
       when is_binary(pattern) and pattern != "" do
    {pattern, opts}
  end

  defp active_search_query(_state), do: nil

  @doc "Returns the current match being confirmed, or nil."
  @spec current_confirm_match(state()) :: search_match() | nil
  def current_confirm_match(%{
        workspace: %{
          editing: %{
            mode: :substitute_confirm,
            mode_state: %SubstituteConfirmState{} = ms
          }
        }
      }) do
    SubstituteConfirmState.current_match(ms)
  end

  def current_confirm_match(_state), do: nil
end
