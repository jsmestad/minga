defmodule MingaEditor.Commands.Helpers do
  @moduledoc """
  Shared helper functions used across MingaEditor.Commands sub-modules.

  All functions are public so sub-modules can call them directly. These
  helpers are intentionally not part of the public Commands API — callers
  should use `MingaEditor.Commands.execute/2` instead.
  """

  alias Minga.Buffer
  alias Minga.Buffer.Document
  alias Minga.Buffer.Lines
  alias Minga.Clipboard
  alias Minga.Core.Unicode
  alias Minga.Editing, as: CoreEditing
  alias Minga.Editing.Motion.Char
  alias Minga.Editing.Motion.Line
  alias MingaEditor.Editing
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.State.Registers
  alias MingaEditor.FoldMap
  alias Minga.Mode.State, as: ModeState
  alias Minga.Parser.Manager, as: ParserManager

  require Minga.Editing.Motion.Word, as: Word

  @typedoc "Internal editor state."
  @type state :: EditorState.t()

  @typedoc "Operator kind for register and range operations."
  @type operator_action :: :change | :delete | :yank
  @typep prepared_word ::
           {:word_range, Buffer.document(),
            {:charwise, Buffer.position(), Buffer.position()}
            | {:linewise, non_neg_integer(), non_neg_integer()}}
  @typep char_search ::
           {:char_search, Char.direction(), String.t(), pos_integer(), Char.search_kind()}
  @typep file_jump :: Minga.Buffer.Operation.file_jump_motion()
  @word_actions %{
    delete_motion: :delete,
    delete_motion_counted: :delete,
    change_motion: :change,
    change_motion_counted: :change,
    yank_motion: :yank,
    yank_motion_counted: :yank
  }

  @typedoc "Text object action kind."
  @type text_object_action :: :delete | :yank | :change

  @typedoc "Clipboard sync mode controlling automatic system clipboard integration."
  @type clipboard_mode :: :unnamedplus | :unnamed | :none

  # ── Register helpers ────────────────────────────────────────────────────────

  @doc """
  Writes `text` into the appropriate register(s) based on `reg.active`
  and the operation kind (`:yank` or `:delete`).

  Reads `clipboard_mode` from `state` to decide whether to sync to the
  system clipboard. The 4-arity version lets callers override this
  explicitly (useful in tests to avoid depending on global Options state).
  """
  @spec put_register(state(), String.t(), :yank | :delete, Registers.reg_type()) :: state()
  def put_register(state, text, kind, reg_type \\ :charwise) do
    put_register_with_clipboard(state, text, kind, reg_type, resolve_clipboard(state))
  end

  @doc """
  Like `put_register/4` but with an explicit clipboard mode override.
  Used in tests to avoid depending on global Options state.
  """
  @spec put_register_with_clipboard_override(
          state(),
          String.t(),
          :yank | :delete,
          Registers.reg_type(),
          clipboard_mode()
        ) :: state()
  def put_register_with_clipboard_override(state, text, kind, reg_type, clipboard) do
    put_register_with_clipboard(state, text, kind, reg_type, clipboard)
  end

  @doc "Writes registers and copies once to the system clipboard for an explicit copy action."
  @spec put_register_and_sync(state(), String.t(), :yank | :delete, Registers.reg_type()) ::
          state()
  def put_register_and_sync(state, text, kind, reg_type) do
    if Editing.active_register(state) == "+" do
      put_register_with_clipboard(state, text, kind, reg_type, :none)
    else
      state
      |> put_register_with_clipboard(text, kind, reg_type, :none)
      |> force_clipboard_sync(text)
    end
  end

  @spec put_register_with_clipboard(
          state(),
          String.t(),
          :yank | :delete,
          Registers.reg_type(),
          clipboard_mode()
        ) :: state()
  defp put_register_with_clipboard(state, text, kind, reg_type, clipboard) do
    name = Editing.active_register(state)

    case name do
      "_" ->
        reset_active_register(state)

      "+" ->
        Clipboard.write_async(text, state.interaction.clipboard_server)

        state
        |> write_unnamed(text, reg_type)
        |> maybe_write_yank(text, kind, reg_type)
        |> reset_active_register()

      name when name >= "A" and name <= "Z" ->
        lower = String.downcase(name)
        reg = Editing.registers(state)

        {appended, appended_type} =
          Registers.append_entry(Registers.get(reg, lower), {text, reg_type})

        state
        |> put_in_register(lower, appended, appended_type)
        |> write_unnamed(text, reg_type)
        |> maybe_write_yank(text, kind, reg_type)
        |> maybe_sync_clipboard(text, clipboard)
        |> reset_active_register()

      name when name >= "a" and name <= "z" ->
        state
        |> put_in_register(name, text, reg_type)
        |> write_unnamed(text, reg_type)
        |> maybe_write_yank(text, kind, reg_type)
        |> maybe_sync_clipboard(text, clipboard)
        |> reset_active_register()

      _ ->
        effective_name = if name == "", do: "", else: name

        state
        |> put_in_register(effective_name, text, reg_type)
        |> maybe_write_yank(text, kind, reg_type)
        |> maybe_sync_clipboard(text, clipboard)
        |> reset_active_register()
    end
  end

  @doc """
  Reads from the active register, falling back to the unnamed register.

  When `clipboard: :unnamedplus` is set and the active register is unnamed
  (no explicit `"x` prefix), the system clipboard is read and preferred
  if it contains content that differs from the stored unnamed register
  (indicating the user copied something in another app).

  Reads `clipboard_mode` from `state` by default. The 2-arity version
  lets callers override this explicitly for testing.
  """
  @spec get_register(state()) :: {String.t() | nil, Registers.reg_type(), state()}
  def get_register(state) do
    get_register(state, resolve_clipboard(state))
  end

  @spec get_register(state(), clipboard_mode()) ::
          {String.t() | nil, Registers.reg_type(), state()}
  def get_register(state, clipboard) do
    name = Editing.active_register(state)

    if name == "+" do
      text = Clipboard.read(state.interaction.clipboard_server)
      {text, :charwise, reset_active_register(state)}
    else
      reg = Editing.registers(state)
      key = if name == "", do: "", else: name
      entry = Registers.get(reg, key)

      {text, reg_type} =
        case entry do
          {t, ty} -> {t, ty}
          nil -> {nil, :charwise}
        end

      {final_text, final_type} =
        maybe_read_clipboard(key, text, reg_type, clipboard, state.interaction.clipboard_server)

      {final_text, final_type, reset_active_register(state)}
    end
  end

  # When pasting from the unnamed register with clipboard sync enabled,
  # check the system clipboard. If its content differs from what we stored,
  # the user copied something externally, so prefer the clipboard content.
  # Clipboard reads are always :charwise since we have no type metadata.
  @spec maybe_read_clipboard(
          String.t(),
          String.t() | nil,
          Registers.reg_type(),
          clipboard_mode(),
          GenServer.server()
        ) :: {String.t() | nil, Registers.reg_type()}
  defp maybe_read_clipboard("", stored, reg_type, clipboard, server) do
    if clipboard in [:unnamedplus, :unnamed] do
      read_clipboard_or_fallback(stored, reg_type, server)
    else
      {stored, reg_type}
    end
  end

  defp maybe_read_clipboard(_key, stored, reg_type, _clipboard, _server), do: {stored, reg_type}

  @spec read_clipboard_or_fallback(String.t() | nil, Registers.reg_type(), GenServer.server()) ::
          {String.t() | nil, Registers.reg_type()}
  defp read_clipboard_or_fallback(stored, reg_type, server) do
    case Clipboard.read(server) do
      nil -> {stored, reg_type}
      "" -> {stored, reg_type}
      clipboard_text when clipboard_text != stored -> {clipboard_text, :charwise}
      _same -> {stored, reg_type}
    end
  end

  @spec put_in_register(state(), String.t(), String.t(), Registers.reg_type()) :: state()
  def put_in_register(state, name, text, reg_type \\ :charwise) do
    Editing.put_register(state, name, text, reg_type)
  end

  @spec write_unnamed(state(), String.t(), Registers.reg_type()) :: state()
  def write_unnamed(state, text, reg_type \\ :charwise),
    do: put_in_register(state, "", text, reg_type)

  @spec maybe_write_yank(state(), String.t(), :yank | :delete, Registers.reg_type()) :: state()
  def maybe_write_yank(state, text, :yank, reg_type),
    do: put_in_register(state, "0", text, reg_type)

  def maybe_write_yank(state, _text, :delete, _reg_type), do: state

  @doc """
  Syncs text to the system clipboard when the `clipboard` option is set
  to `:unnamedplus` or `:unnamed`. Called automatically by `put_register/4`
  for all register writes except `"_"` (black hole) and `"+"` (explicit
  clipboard, which already writes directly).

  The `clipboard` parameter is passed through from `put_register/4` so
  the decision is made once at the top of the call chain.
  """
  @spec maybe_sync_clipboard(state(), String.t(), clipboard_mode()) :: state()
  def maybe_sync_clipboard(state, text, clipboard) when clipboard in [:unnamedplus, :unnamed] do
    force_clipboard_sync(state, text)
  end

  def maybe_sync_clipboard(state, _text, _clipboard), do: state

  @doc """
  Unconditionally syncs text to the system clipboard, regardless of the
  user's `clipboard` config setting. Used by Cmd+C/X menu actions which
  are explicitly system clipboard operations.
  """
  @spec force_clipboard_sync(state(), String.t()) :: state()
  def force_clipboard_sync(state, text) do
    Clipboard.write_async(text, state.interaction.clipboard_server)

    state
  end

  @spec reset_active_register(state()) :: state()
  def reset_active_register(state),
    do: Editing.reset_active_register(state)

  # Reads clipboard mode from the active buffer's options. Falls back to
  # :none if no buffer is active (safe default: no clipboard calls).
  @spec resolve_clipboard(state()) :: clipboard_mode()
  defp resolve_clipboard(%{workspace: %{buffers: %{active: buf}}}) when is_pid(buf) do
    Buffer.get_option(buf, :clipboard)
  catch
    :exit, _ -> :none
  end

  defp resolve_clipboard(_state), do: :none

  # ── Yank flash ─────────────────────────────────────────────────────────────

  alias Minga.Config
  alias MingaEditor.Shell.Traditional.FlashesWorkflow
  alias MingaEditor.Shell.Traditional.YankFlash

  @doc """
  Starts a yank flash highlight on the yanked region if the feature is enabled.

  When active, cancels any existing yank flash, adds a highlight decoration
  to the buffer, and schedules the first timer step. No-op in headless mode
  or when the `:yank_flash` config option is false.
  """
  @spec maybe_start_yank_flash(
          state(),
          pid(),
          Buffer.position(),
          Buffer.position(),
          YankFlash.range_type()
        ) :: state()
  def maybe_start_yank_flash(state, buf, start_pos, end_pos, range_type) do
    if state.frontend.backend != :headless and Config.get(:yank_flash) do
      do_start_yank_flash(state, buf, start_pos, end_pos, range_type)
    else
      state
    end
  end

  @spec do_start_yank_flash(
          state(),
          pid(),
          Buffer.position(),
          Buffer.position(),
          YankFlash.range_type()
        ) :: state()
  defp do_start_yank_flash(state, buf, start_pos, end_pos, range_type),
    do: FlashesWorkflow.replace_yank(state, buf, start_pos, end_pos, range_type)

  # ── Positional helpers ──────────────────────────────────────────────────────

  @doc "Returns the two positions sorted so the lesser comes first."
  @spec sort_positions(Buffer.position(), Buffer.position()) ::
          {Buffer.position(), Buffer.position()}
  def sort_positions({l1, c1} = p1, {l2, c2} = p2) do
    if {l1, c1} <= {l2, c2}, do: {p1, p2}, else: {p2, p1}
  end

  @doc "Saves the jump position when the cursor crosses a line boundary."
  @spec save_jump_pos(state(), Buffer.position(), Buffer.position()) :: state()
  def save_jump_pos(state, {from_line, _} = from_pos, {to_line, _})
      when from_line != to_line do
    Editing.save_jump_pos(state, from_pos)
  end

  def save_jump_pos(state, _from_pos, _to_pos), do: state

  # ── Motion application ──────────────────────────────────────────────────────

  @doc "Applies a `(buf, pos) -> new_pos` motion function to the buffer cursor."
  @spec apply_motion(pid(), Buffer.motion_fun()) :: :ok
  def apply_motion(buf, motion_fn) do
    Buffer.apply_motion(buf, motion_fn)
  end

  @doc "Resolves a motion atom to a new position in the buffer."
  @spec resolve_motion(Buffer.document(), CoreEditing.Motion.position(), atom(), pid()) ::
          CoreEditing.Motion.position()
  def resolve_motion(buf, cursor, :word_forward, _buffer_id),
    do: CoreEditing.word_forward(buf, cursor)

  def resolve_motion(buf, cursor, :word_backward, _buffer_id),
    do: CoreEditing.word_backward(buf, cursor)

  def resolve_motion(buf, cursor, :word_end, _buffer_id), do: CoreEditing.word_end(buf, cursor)

  def resolve_motion(buf, cursor, :line_start, _buffer_id),
    do: CoreEditing.line_start(buf, cursor)

  def resolve_motion(buf, cursor, :line_end, _buffer_id), do: CoreEditing.line_end(buf, cursor)

  def resolve_motion(buf, _cursor, :document_start, _buffer_id),
    do: CoreEditing.document_start(buf)

  def resolve_motion(buf, _cursor, :document_end, _buffer_id), do: CoreEditing.document_end(buf)

  def resolve_motion(buf, cursor, :first_non_blank, _buffer_id),
    do: CoreEditing.first_non_blank(buf, cursor)

  def resolve_motion(_buf, cursor, :half_page_down, _buffer_id), do: cursor
  def resolve_motion(_buf, cursor, :half_page_up, _buffer_id), do: cursor
  def resolve_motion(_buf, cursor, :page_down, _buffer_id), do: cursor
  def resolve_motion(_buf, cursor, :page_up, _buffer_id), do: cursor

  def resolve_motion(buf, cursor, :word_forward_big, _buffer_id),
    do: CoreEditing.word_forward_big(buf, cursor)

  def resolve_motion(buf, cursor, :word_backward_big, _buffer_id),
    do: CoreEditing.word_backward_big(buf, cursor)

  def resolve_motion(buf, cursor, :word_end_big, _buffer_id),
    do: CoreEditing.word_end_big(buf, cursor)

  def resolve_motion(buf, cursor, :paragraph_forward, _buffer_id),
    do: CoreEditing.paragraph_forward(buf, cursor)

  def resolve_motion(buf, cursor, :paragraph_backward, _buffer_id),
    do: CoreEditing.paragraph_backward(buf, cursor)

  def resolve_motion(_buf, cursor, :match_bracket, buffer_pid) do
    case request_match_item(buffer_pid, cursor) do
      nil -> cursor
      match -> match
    end
  end

  def resolve_motion(_buf, cursor, _unknown, _buffer_id), do: cursor

  @doc "Resolves a motion target, preserving no-match results for tree-sitter motions."
  @spec resolve_motion_target(Buffer.document(), CoreEditing.Motion.position(), atom(), pid()) ::
          CoreEditing.Motion.position() | nil
  def resolve_motion_target(_buf, cursor, :match_bracket, buffer_pid),
    do: request_match_item(buffer_pid, cursor)

  def resolve_motion_target(buf, cursor, motion, buffer_pid),
    do: resolve_motion(buf, cursor, motion, buffer_pid)

  @doc "Resolves a motion target through the configured parser manager."
  @spec resolve_motion_target(
          Buffer.document(),
          CoreEditing.Motion.position(),
          atom(),
          pid(),
          GenServer.server()
        ) :: CoreEditing.Motion.position() | nil
  def resolve_motion_target(_buf, cursor, :match_bracket, buffer_pid, parser_manager),
    do: request_match_item(buffer_pid, cursor, parser_manager)

  def resolve_motion_target(buf, cursor, motion, buffer_pid, _parser_manager),
    do: resolve_motion(buf, cursor, motion, buffer_pid)

  @doc "Applies a counted find-char or repeat motion in the given direction."
  @spec apply_find_char(
          pid(),
          ModeState.find_direction(),
          String.t(),
          pos_integer(),
          :initial | :repeat
        ) ::
          :ok
  def apply_find_char(buf, dir, char, count, kind) do
    Buffer.apply_motion(buf, fn doc, cursor ->
      CoreEditing.find_char(doc, cursor, dir, char, count, kind)
    end)
  end

  @doc "Reverses a find-char direction (`f`↔`F`, `t`↔`T`)."
  @spec reverse_find_direction(ModeState.find_direction()) :: ModeState.find_direction()
  def reverse_find_direction(:f), do: :F
  def reverse_find_direction(:F), do: :f
  def reverse_find_direction(:t), do: :T
  def reverse_find_direction(:T), do: :t

  # ── Operator helpers ────────────────────────────────────────────────────────

  @doc "Prepares operator motions and resolves character repeat history before admission."
  @spec prepare_operator_command(pid(), state(), Minga.Mode.command()) ::
          {:no_motion | Minga.Mode.command(), state()}
  def prepare_operator_command(
        _buf,
        state,
        {_, {:char_search, dir, char, _, :initial}} = command
      ) do
    state = Editing.remember_find_char(state, dir, char)
    {command, state}
  end

  def prepare_operator_command(_buf, state, {name, {:char_search_repeat, repeat, count}}) do
    case state.workspace.editing.last_find_char do
      nil ->
        {:no_motion, state}

      {dir, char} ->
        dir = if repeat == :reverse, do: reverse_find_direction(dir), else: dir
        search = {:char_search, dir, char, count, :repeat}
        {{name, search}, state}
    end
  end

  def prepare_operator_command(buf, state, cmd)
      when is_tuple(cmd) and tuple_size(cmd) in [2, 3] and is_map_key(@word_actions, elem(cmd, 0)) and
             Word.is_word_motion(elem(cmd, 1)) do
    action = Map.fetch!(@word_actions, elem(cmd, 0))
    count = if tuple_size(cmd) == 3, do: elem(cmd, 2), else: 1

    case prepare_word(buf, elem(cmd, 1), count, action) do
      :no_motion ->
        {:no_motion, state}

      prepared ->
        # Before/around advice can move the cursor or select a different buffer. In that case resolve at execution.
        cmd =
          if Minga.Config.Advice.advised?(elem(cmd, 0)), do: cmd, else: put_elem(cmd, 1, prepared)

        {cmd, state}
    end
  end

  def prepare_operator_command(_buf, state, cmd), do: {cmd, state}

  @spec prepare_word(pid(), atom(), pos_integer(), operator_action()) ::
          :no_motion | prepared_word()
  defp prepare_word(buf, motion, count, action) do
    doc = Buffer.snapshot(buf)

    case Word.operator_range(doc, Document.cursor(doc), action, motion, count) do
      :no_motion -> :no_motion
      range -> {:word_range, doc, range}
    end
  end

  @doc "Applies a delete, change, or yank operator over a motion range."
  @spec apply_operator_motion(
          pid(),
          state(),
          atom() | prepared_word() | char_search() | file_jump(),
          operator_action()
        ) ::
          state()
  def apply_operator_motion(buf, state, motion, action) when Word.is_word_motion(motion),
    do: apply_word(buf, state, prepare_word(buf, motion, 1, action), action)

  def apply_operator_motion(buf, state, {:word_range, _, _} = prepared, action),
    do: apply_word(buf, state, prepared, action)

  def apply_operator_motion(buf, state, {:char_search, _, _, _, _} = search, action) do
    committed_operator_state(buf, state, search, action)
  end

  def apply_operator_motion(buf, state, :line_end, action) do
    gb = Buffer.snapshot(buf)
    {line, _col} = cursor = Document.cursor(gb)

    case Line.last_content_character(gb, line) do
      {_, _} = target when cursor <= target ->
        apply_operator_range(buf, gb, state, cursor, target, action, false)

      _ ->
        state
    end
  end

  def apply_operator_motion(buf, state, motion, action)
      when motion in [:document_start, :document_end, :line_start, :first_non_blank] do
    committed_operator_state(buf, state, motion, action)
  end

  def apply_operator_motion(buf, state, {:goto_line, _} = motion, action) do
    committed_operator_state(buf, state, motion, action)
  end

  def apply_operator_motion(buf, state, motion, action) do
    gb = Buffer.snapshot(buf)
    cursor = Document.cursor(gb)

    case resolve_motion_target(gb, cursor, motion, buf, state.parser.parser_manager) do
      nil ->
        state

      target ->
        {first, last} = sort_positions(cursor, target)

        apply_operator_range(
          buf,
          gb,
          state,
          first,
          operator_target(gb, motion, last),
          action,
          false
        )
    end
  end

  @doc "Applies a counted operator over one range."
  @spec apply_operator_motion_counted(
          pid(),
          state(),
          atom() | prepared_word(),
          pos_integer(),
          operator_action()
        ) :: state()
  def apply_operator_motion_counted(buf, state, :line_end, count, action) when count > 1 do
    gb = Buffer.snapshot(buf)
    cursor = Document.cursor(gb)
    {line, col} = cursor
    last_line = Document.line_count(gb) - 1

    if line == last_line do
      state
    else
      end_line = min(line + count - 1, last_line)
      target = counted_line_end_target(gb, end_line)

      if action == :delete and linewise_delete_start?(gb, cursor) do
        apply_counted_linewise(buf, state, line, col, end_line, action)
      else
        {start_pos, end_pos} = sort_positions(cursor, target)
        apply_operator_range(buf, gb, state, start_pos, end_pos, action, action == :delete)
      end
    end
  end

  def apply_operator_motion_counted(buf, state, motion, count, action)
      when Word.is_word_motion(motion) and count > 1,
      do: apply_word(buf, state, prepare_word(buf, motion, count, action), action)

  def apply_operator_motion_counted(buf, state, {:word_range, _, _} = prepared, count, action)
      when count > 1,
      do: apply_word(buf, state, prepared, action)

  @spec apply_word(pid(), state(), :no_motion | prepared_word(), operator_action()) :: state()
  defp apply_word(_buf, state, :no_motion, _action), do: state

  defp apply_word(
         buf,
         state,
         {:word_range, doc, {:charwise, {line, 0} = pos, {line, 0}}},
         :change
       ) do
    if Document.line_at(doc, line) == "",
      do: reset_active_register(state),
      else: apply_operator_range(buf, doc, state, pos, pos, :change, false)
  end

  defp apply_word(buf, state, {:word_range, doc, {:charwise, first, last}}, action),
    do: apply_operator_range(buf, doc, state, first, last, action, action == :delete)

  defp apply_word(buf, state, {:word_range, _doc, {:linewise, first, last}}, action),
    do: apply_counted_linewise(buf, state, first, 0, last, action)

  @doc "Applies an operator atomically and publishes register text only from its committed range."
  @spec apply_committed_operator(
          pid(),
          state(),
          char_search() | file_jump() | Line.origin_motion() | {:around_word, pos_integer()},
          operator_action()
        ) ::
          {:ok, state()} | {:error, state()}
  def apply_committed_operator(buf, state, {:char_search, dir, char, count, kind}, action) do
    result = Buffer.apply_char_operator(buf, dir, char, count, kind, action)
    publish_operator_result(buf, state, result, action, :charwise)
  end

  def apply_committed_operator(buf, state, motion, action)
      when motion in [:line_start, :first_non_blank] do
    result = Buffer.apply_line_origin_operator(buf, motion, action)
    publish_operator_result(buf, state, result, action, :charwise)
  end

  def apply_committed_operator(buf, state, {:around_word, count}, action) do
    oracle = Capabilities.width_oracle(state.frontend.capabilities)

    case Buffer.apply_around_word_operator(buf, count, action, oracle) do
      {:ok, type, text, first, last} ->
        publish_operator_result(buf, state, {:ok, text, first, last}, action, type)

      failure ->
        publish_operator_result(buf, state, failure, action, :charwise)
    end
  end

  def apply_committed_operator(buf, state, motion, action) do
    oracle = Capabilities.width_oracle(state.frontend.capabilities)
    result = Buffer.apply_file_jump_operator(buf, motion, action, oracle)
    publish_operator_result(buf, state, result, action, :linewise)
  end

  @spec publish_operator_result(
          pid(),
          state(),
          Buffer.Process.char_operator_result() | Buffer.Process.file_jump_operator_result(),
          operator_action(),
          Registers.reg_type()
        ) :: {:ok, state()} | {:error, state()}
  defp publish_operator_result(buf, state, result, action, type) do
    case result do
      :no_motion ->
        {:error, state}

      {:error, :read_only} ->
        {:error,
         MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Buffer is read-only")}

      {:ok, :empty} when action == :yank ->
        {:ok, put_register(state, "", :yank)}

      {:ok, :empty} ->
        {:ok, Editing.reset_active_register(state)}

      {:ok, text, first, last} when action == :yank ->
        state = put_register(state, text, :yank, type)
        {:ok, maybe_start_yank_flash(state, buf, first, last, type)}

      {:ok, text, _first, _last} ->
        {:ok, put_register(state, text, :delete, type)}
    end
  end

  @spec committed_operator_state(
          pid(),
          state(),
          char_search() | file_jump() | Line.origin_motion() | {:around_word, pos_integer()},
          operator_action()
        ) ::
          state()
  defp committed_operator_state(buf, state, motion, action) do
    case apply_committed_operator(buf, state, motion, action) do
      {:ok, state} -> state
      {:error, state} -> reset_active_register(state)
    end
  end

  @spec counted_line_end_target(Buffer.document(), pos_integer()) ::
          CoreEditing.Motion.position()
  defp counted_line_end_target(gb, end_line) do
    Line.last_content_character(gb, end_line) ||
      {end_line - 1, Lines.content_length(gb, end_line - 1)}
  end

  @spec apply_counted_linewise(
          pid(),
          state(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          operator_action()
        ) :: state()
  defp apply_counted_linewise(buf, state, start_line, start_col, end_line, action) do
    case action do
      :delete ->
        text = Buffer.linewise_register_text(buf, start_line, end_line)
        Buffer.delete_lines(buf, start_line, end_line)
        normalize_counted_delete_cursor(buf, {start_line, start_col})
        put_register(state, text, :delete, :linewise)

      :change ->
        {:ok, text} = Buffer.change_lines(buf, start_line, end_line)
        put_register(state, text, :delete, :linewise)

      :yank ->
        text = Buffer.linewise_register_text(buf, start_line, end_line)
        state = put_register(state, text, :yank, :linewise)
        maybe_start_yank_flash(state, buf, {start_line, 0}, {end_line, 0}, :linewise)
    end
  end

  @spec apply_operator_range(
          pid(),
          Buffer.document(),
          state(),
          CoreEditing.Motion.position(),
          CoreEditing.Motion.position(),
          operator_action(),
          boolean()
        ) :: state()
  defp apply_operator_range(buf, gb, state, start_pos, end_pos, action, normalize_cursor?) do
    text = Document.content_between_inclusive(gb, start_pos, end_pos)

    case action do
      action when action in [:change, :delete] ->
        Buffer.delete_range(buf, start_pos, end_pos)
        state = put_register(state, text, :delete)

        if normalize_cursor? do
          normalize_counted_delete_cursor(buf, start_pos)
        end

        state

      :yank ->
        state = put_register(state, text, :yank)
        maybe_start_yank_flash(state, buf, start_pos, end_pos, :charwise)
    end
  end

  @spec normalize_counted_delete_cursor(pid(), CoreEditing.Motion.position()) :: :ok
  defp normalize_counted_delete_cursor(buf, {line, col}) do
    {_, end_col} = CoreEditing.line_end(Buffer.snapshot(buf), {line, 0})
    Buffer.move_to(buf, {line, min(col, end_col)})
  end

  @spec linewise_delete_start?(Buffer.document(), CoreEditing.Motion.position()) :: boolean()
  defp linewise_delete_start?(gb, {line, col}) do
    text = Document.line_at(gb, line) || ""
    prefix = binary_part(text, 0, min(col, byte_size(text)))
    {_, first_non_blank_col} = CoreEditing.first_non_blank(gb, {line, 0})

    col <= first_non_blank_col or Enum.all?(String.to_charlist(prefix), &(&1 in [?\s, ?\t]))
  end

  @spec operator_target(Buffer.document(), atom(), CoreEditing.Motion.position()) ::
          CoreEditing.Motion.position()
  defp operator_target(buf, :match_bracket, {line, col}) do
    line_text = Document.line_at(buf, line) || ""
    {line, match_item_operator_col(line_text, col)}
  end

  defp operator_target(_buf, _motion, target), do: target

  @spec match_item_operator_col(String.t(), non_neg_integer()) :: non_neg_integer()
  defp match_item_operator_col(line_text, col) when col >= byte_size(line_text), do: col

  defp match_item_operator_col(line_text, col) do
    if match_item_token_byte?(:binary.at(line_text, col)) do
      match_item_token_end_col(line_text, col + 1)
    else
      col
    end
  end

  @spec match_item_token_end_col(String.t(), non_neg_integer()) :: non_neg_integer()
  defp match_item_token_end_col(line_text, col) when col >= byte_size(line_text),
    do: byte_size(line_text) - 1

  defp match_item_token_end_col(line_text, col) do
    if match_item_token_byte?(:binary.at(line_text, col)) do
      match_item_token_end_col(line_text, col + 1)
    else
      col - 1
    end
  end

  @spec match_item_token_byte?(byte()) :: boolean()
  defp match_item_token_byte?(byte) do
    byte in ?a..?z or byte in ?A..?Z or byte in ?0..?9 or byte in [?_, ?-, ?:]
  end

  @doc "Applies a delete or yank operator over a text object range."
  @spec apply_text_object(state(), atom(), term(), text_object_action()) :: state()
  def apply_text_object(
        %{workspace: %{buffers: %{active: buf}}} = state,
        modifier,
        :minga_change,
        action
      ) do
    case Buffer.review_text_object(buf, modifier, action) do
      {:operated, kind, text, {first, last}} when action == :yank ->
        state
        |> put_register(text, :yank, kind)
        |> maybe_start_yank_flash(buf, first, last, kind)

      {:operated, kind, text, _range} ->
        put_register(state, text, :delete, kind)

      :empty ->
        state
    end
  end

  def apply_text_object(%{workspace: %{buffers: %{active: buf}}} = state, :around, :word, action) do
    committed_operator_state(buf, state, {:around_word, 1}, action)
  end

  def apply_text_object(
        %{workspace: %{buffers: %{active: buf}}} = state,
        :around,
        {:word, count},
        action
      ) do
    committed_operator_state(buf, state, {:around_word, count}, action)
  end

  def apply_text_object(%{workspace: %{buffers: %{active: buf}}} = state, modifier, spec, action) do
    gb = Buffer.snapshot(buf)
    cursor = Document.cursor(gb)

    range =
      compute_text_object_range(gb, cursor, modifier, spec, buf, state.parser.parser_manager)

    case {linewise_spec?(spec), action, range} do
      {_, _, nil} ->
        state

      {true, :delete, {start_pos, end_pos}} ->
        apply_linewise_text_object(buf, state, start_pos, end_pos, :delete)

      {true, :change, {start_pos, end_pos}} ->
        apply_linewise_text_object(buf, state, start_pos, end_pos, :change)

      {true, :yank, {start_pos, end_pos}} ->
        apply_linewise_text_object(buf, state, start_pos, end_pos, :yank)

      # An empty inner quote has a valid insertion point but no character to operate on.
      {false, action, {first, last}} when first > last ->
        Buffer.move_to(buf, first)
        if action == :yank, do: put_register(state, "", :yank), else: reset_active_register(state)

      {false, :delete, {start_pos, end_pos}} ->
        text = Document.content_between_inclusive(gb, start_pos, end_pos)
        Buffer.delete_range(buf, start_pos, end_pos)
        put_register(state, text, :delete)

      {false, :change, {start_pos, end_pos}} ->
        text = Document.content_between_inclusive(gb, start_pos, end_pos)
        Buffer.delete_range(buf, start_pos, end_pos)
        put_register(state, text, :delete)

      {false, :yank, {start_pos, end_pos}} ->
        text = Document.content_between_inclusive(gb, start_pos, end_pos)
        state = put_register(state, text, :yank)
        maybe_start_yank_flash(state, buf, start_pos, end_pos, :charwise)
    end
  end

  defp apply_linewise_text_object(
         buf,
         state,
         {start_line, _start_col},
         {end_line, _end_col},
         action
       ) do
    first_line = min(start_line, end_line)
    last_line = max(start_line, end_line)

    case action do
      :delete ->
        text = Buffer.linewise_register_text(buf, first_line, last_line)
        Buffer.delete_lines(buf, first_line, last_line)
        put_register(state, text, :delete, :linewise)

      :change ->
        {:ok, text} = Buffer.change_lines(buf, first_line, last_line)
        put_register(state, text, :delete, :linewise)

      :yank ->
        text = Buffer.linewise_register_text(buf, first_line, last_line)
        state = put_register(state, text, :yank, :linewise)
        maybe_start_yank_flash(state, buf, {first_line, 0}, {last_line, 0}, :linewise)
    end
  end

  @spec linewise_spec?(term()) :: boolean()
  defp linewise_spec?(:paragraph), do: true
  defp linewise_spec?(_spec), do: false

  @doc "Computes the range for a text object modifier + spec pair."
  @spec compute_text_object_range(
          Buffer.document(),
          CoreEditing.TextObject.position(),
          atom(),
          term(),
          pid(),
          GenServer.server()
        ) :: CoreEditing.TextObject.range()
  def compute_text_object_range(
        buf,
        pos,
        modifier,
        spec,
        buffer_pid,
        parser_manager \\ ParserManager
      )

  def compute_text_object_range(buf, pos, :inner, :word, _buffer_pid, _manager),
    do: CoreEditing.select_inner_word(buf, pos)

  def compute_text_object_range(buf, pos, :around, :word, _buffer_pid, _manager),
    do: CoreEditing.select_around_word(buf, pos)

  def compute_text_object_range(buf, pos, :inner, {:quote, q}, _buffer_pid, _manager),
    do: CoreEditing.select_inner_quotes(buf, pos, q)

  def compute_text_object_range(buf, pos, :around, {:quote, q}, _buffer_pid, _manager),
    do: CoreEditing.select_around_quotes(buf, pos, q)

  def compute_text_object_range(buf, pos, :inner, {:paren, open, close}, _buffer_pid, _manager),
    do: CoreEditing.select_inner_parens(buf, pos, open, close)

  def compute_text_object_range(buf, pos, :around, {:paren, open, close}, _buffer_pid, _manager),
    do: CoreEditing.select_around_parens(buf, pos, open, close)

  def compute_text_object_range(buf, pos, :inner, :paragraph, _buffer_pid, _manager),
    do: CoreEditing.select_inner_paragraph(buf, pos)

  def compute_text_object_range(buf, pos, :around, :paragraph, _buffer_pid, _manager),
    do: CoreEditing.select_around_paragraph(buf, pos)

  def compute_text_object_range(buf, pos, :inner, :sentence, _buffer_pid, _manager),
    do: CoreEditing.select_inner_sentence(buf, pos)

  def compute_text_object_range(buf, pos, :around, :sentence, _buffer_pid, _manager),
    do: CoreEditing.select_around_sentence(buf, pos)

  def compute_text_object_range(
        _buf,
        {line, col},
        :inner,
        {:structural, type},
        buffer_pid,
        parser_manager
      ) do
    capture = Atom.to_string(type) <> ".inside"
    tree_data = request_textobject(buffer_pid, line, col, capture, parser_manager)
    CoreEditing.select_structural_inner(tree_data)
  end

  def compute_text_object_range(
        _buf,
        {line, col},
        :around,
        {:structural, type},
        buffer_pid,
        parser_manager
      ) do
    capture = Atom.to_string(type) <> ".around"
    tree_data = request_textobject(buffer_pid, line, col, capture, parser_manager)
    CoreEditing.select_structural_around(tree_data)
  end

  def compute_text_object_range(_buf, _pos, modifier, :minga_change, buffer_pid, _manager) do
    case Buffer.review_text_object(buffer_pid, modifier, :range) do
      {:range, first, last} -> {first, last}
      :empty -> nil
    end
  end

  def compute_text_object_range(_buf, _pos, _modifier, _spec, _buffer_pid, _manager), do: nil

  @doc """
  Moves the buffer cursor by `delta` visible lines, clamping to the first and last line.

  A closed fold in `folds` counts as one line, so the cursor lands on a line the window shows, never inside a fold.
  The column stays, clamped to the target line's last grapheme.
  """
  @spec page_move(pid(), FoldMap.t(), integer()) :: :ok
  def page_move(buf, %FoldMap{} = folds, delta) when is_integer(delta) do
    Buffer.apply_motion(buf, fn doc, {line, col} ->
      last_visible = max(FoldMap.visible_line_count(folds, Document.line_count(doc)) - 1, 0)
      visible = FoldMap.buffer_to_visible(folds, line)

      target_line =
        FoldMap.visible_to_buffer(folds, (visible + delta) |> max(0) |> min(last_visible))

      {target_line, page_column(doc, target_line, col)}
    end)
  end

  @doc "Moves the buffer cursor to `line` for a page motion, keeping its column clamped to the line's last grapheme."
  @spec page_move_to(pid(), non_neg_integer()) :: :ok
  def page_move_to(buf, line) when is_integer(line) and line >= 0 do
    Buffer.apply_motion(buf, fn doc, {_line, col} ->
      target_line = min(line, max(Document.line_count(doc) - 1, 0))
      {target_line, page_column(doc, target_line, col)}
    end)
  end

  @spec page_column(Document.t(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  defp page_column(doc, line, col) do
    case Document.lines(doc, line, 1) do
      [text] when byte_size(text) > 0 -> min(col, Unicode.last_grapheme_byte_offset(text))
      _ -> 0
    end
  end

  @doc "Toggles the case of a single grapheme."
  @spec toggle_char_case(String.t()) :: String.t()
  def toggle_char_case(char) do
    up = String.upcase(char)
    if char == up, do: String.downcase(char), else: up
  end

  @doc "Returns a human-readable name for the buffer (buffer name, basename, or `[no file]`)."
  @spec buffer_display_name(pid()) :: String.t()
  def buffer_display_name(buf) do
    case Buffer.buffer_name(buf) do
      nil ->
        case Buffer.file_path(buf) do
          nil -> "[no file]"
          path -> Path.basename(path)
        end

      name ->
        name
    end
  end

  # Queries the tree-sitter parser for a textobject range, returning the raw
  # 4-tuple or nil. Gracefully returns nil when the parser is not running.
  @spec request_textobject(
          pid(),
          non_neg_integer(),
          non_neg_integer(),
          String.t(),
          GenServer.server()
        ) :: CoreEditing.TextObject.tree_range()
  defp request_textobject(buffer_pid, row, col, capture_name, parser_manager) do
    ParserManager.request_textobject(buffer_pid, row, col, capture_name, parser_manager)
  catch
    :exit, _ -> nil
  end

  @spec request_match_item(pid(), CoreEditing.Motion.position(), GenServer.server()) ::
          CoreEditing.Motion.position() | nil
  defp request_match_item(buffer_pid, {line, col}, parser_manager) do
    ParserManager.request_match_item(buffer_pid, line, col, parser_manager)
  end

  @spec request_match_item(pid(), CoreEditing.Motion.position()) ::
          CoreEditing.Motion.position() | nil
  defp request_match_item(buffer_pid, position),
    do: request_match_item(buffer_pid, position, ParserManager)
end
