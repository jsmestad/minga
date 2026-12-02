defmodule MingaEditor.State.QuitPrompt do
  @moduledoc """
  The one question Minga asks before it quits with something at stake.

  It is shown only when you have unsaved files or Minga is working on a task. It says what is at stake and offers three answers: `s` saves every unsaved file and quits, `d` drops your unsaved edits and quits, and `esc` cancels. Neither answer discards Minga's unreviewed changes: they wait for review the next time the project opens. The one exception is a prompt `:q!` asked, because `:q!` always gives those changes up.

  `origin` says who asked. `:editor` is a quit command typed in Minga (`SPC q q`, `:q`, `:qa`). `{:force_quit, buffer}` is `:q!` on the last window, which gives up `buffer`'s unsaved edits, so the prompt neither counts nor saves it. `{:application, request_id}` is the native application Quit (⌘Q, the window close button), whose correlated request waits for the answer.
  """

  @typedoc "Who asked to quit."
  @type origin :: :editor | {:force_quit, pid() | nil} | {:application, non_neg_integer()}

  @typedoc "An answer to the prompt."
  @type choice :: :save | :discard | :cancel

  @type t :: %__MODULE__{
          origin: origin(),
          unsaved: non_neg_integer(),
          working: [String.t()],
          generation: pos_integer()
        }

  @enforce_keys [:origin, :unsaved, :working, :generation]
  defstruct [:origin, :unsaved, :working, :generation]

  @choices [
    {:save, "Save all and quit", "s"},
    {:discard, "Discard and quit", "d"},
    {:cancel, "Cancel", "esc"}
  ]

  @doc """
  Builds the prompt when something is at stake, or returns nil when nothing is.

  `unsaved` counts your unsaved files and `working` names the tasks Minga is working on.
  """
  @spec at_stake(origin(), non_neg_integer(), [String.t()]) :: t() | nil
  def at_stake(_origin, 0, []), do: nil

  def at_stake(origin, unsaved, working)
      when is_integer(unsaved) and unsaved >= 0 and is_list(working) do
    %__MODULE__{
      origin: origin,
      unsaved: unsaved,
      working: working,
      generation: Integer.mod(System.unique_integer([:positive, :monotonic]), 0xFFFFFFFE) + 1
    }
  end

  @doc """
  The question with what is at stake, for example "Quit Minga? 2 unsaved files · Minga is working on Fix the parser."
  """
  @spec question(t()) :: String.t()
  def question(%__MODULE__{origin: origin, unsaved: unsaved, working: working}) do
    stakes = Enum.reject([unsaved_text(unsaved), working_text(working)], &is_nil/1)
    base = "Quit Minga? " <> Enum.join(stakes, " · ")

    case working do
      [] -> base
      [_ | _] -> base <> ". " <> stops_text(origin, working)
    end
  end

  @doc "The answers in the order they are offered: `{choice, label, key}`."
  @spec choices() :: [{choice(), String.t(), String.t()}]
  def choices, do: @choices

  @doc "Resolves a clicked answer only for the exact prompt that offered it."
  @spec resolve_activation(t(), non_neg_integer(), binary()) ::
          {:ok, choice()} | {:error, :not_found | :stale_generation}
  def resolve_activation(%__MODULE__{generation: current}, generation, _item_id)
      when current != generation,
      do: {:error, :stale_generation}

  def resolve_activation(%__MODULE__{}, _generation, item_id) do
    case List.keyfind(@choices, item_id, 1) do
      {choice, _label, _key} -> {:ok, choice}
      nil -> {:error, :not_found}
    end
  end

  @doc "Maps a key pressed while the prompt shows to its answer."
  @spec key_choice(non_neg_integer()) :: {:ok, choice()} | :ignore
  def key_choice(?s), do: {:ok, :save}
  def key_choice(?d), do: {:ok, :discard}
  def key_choice(27), do: {:ok, :cancel}
  def key_choice(_codepoint), do: :ignore

  @doc "The command that applies an answer."
  @spec command(choice()) :: :quit_prompt_save | :quit_prompt_discard | :quit_prompt_cancel
  def command(:save), do: :quit_prompt_save
  def command(:discard), do: :quit_prompt_discard
  def command(:cancel), do: :quit_prompt_cancel

  @spec unsaved_text(non_neg_integer()) :: String.t() | nil
  defp unsaved_text(0), do: nil
  defp unsaved_text(1), do: "1 unsaved file"
  defp unsaved_text(count), do: "#{count} unsaved files"

  @spec working_text([String.t()]) :: String.t() | nil
  defp working_text([]), do: nil
  defp working_text([label]), do: "Minga is working on #{label}"
  defp working_text(labels), do: "Minga is working on #{length(labels)} tasks"

  # `:q!` gives up the tasks' unreviewed changes whichever answer quits, so its prompt says so.
  @spec stops_text(origin(), [String.t()]) :: String.t()
  defp stops_text({:force_quit, _buffer}, [_one]),
    do: "Minga's task stops; its changes are discarded."

  defp stops_text({:force_quit, _buffer}, _many),
    do: "Minga's tasks stop; their changes are discarded."

  defp stops_text(_origin, [_one]),
    do: "Minga's task stops; its changes stay for review next time."

  defp stops_text(_origin, _many),
    do: "Minga's tasks stop; their changes stay for review next time."
end
