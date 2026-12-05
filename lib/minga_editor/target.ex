defmodule MingaEditor.Target do
  @moduledoc """
  Resolves frontend identities against the current editor snapshot without effects.

  Resolution never changes selection, consults a buffer process, or reads the
  filesystem. Only resident, currently offered items can be activated.
  """

  alias Minga.Editing.Completion
  alias Minga.Project.FileTree
  alias MingaEditor.Agent.EditTimeline
  alias MingaEditor.FileTree.Row
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.Picker.ActivationOffer
  alias MingaEditor.State.ModalOverlay.Conflict
  alias MingaEditor.State.Prompt, as: PromptState
  alias MingaEditor.State.QuitPrompt
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.Window

  @enforce_keys [:surface, :intent, :generation, :item_id]
  defstruct [:surface, :intent, :generation, :item_id]

  @type t :: %__MODULE__{
          surface: surface(),
          intent: atom(),
          generation: non_neg_integer(),
          item_id: binary()
        }

  @type surface :: :completion | :picker | :file_tree | :command_completion | :timeline | :review
  @type target ::
          {:tab, Tab.id()}
          | {:window, Window.id(), non_neg_integer()}
          | t()
          | {:timeline_entry, non_neg_integer(), binary()}
  @type reason :: :not_found | :stale_generation | :target_mismatch
  @type resolved ::
          {:tab, Tab.t()}
          | {:window, Window.t()}
          | {:completion, Completion.t()}
          | {:picker_item, non_neg_integer(), Item.t()}
          | :picker_dismissal
          | {:file_tree, FileTree.t(), FileTree.entry() | nil}
          | {:command_completion, String.t()}
          | {:prompt, non_neg_integer(), binary()}
          | {:quit_prompt, QuitPrompt.choice()}
          | {:conflict_prompt, Conflict.choice()}
          | {:timeline_entry, String.t(), EditTimeline.Entry.t()}
          | {:timeline_file, non_neg_integer(), String.t()}

  @spec resolve(EditorState.t(), target()) :: {:ok, resolved()} | {:error, reason()}
  def resolve(state, {:tab, id}) do
    case state.shell_runtime.state do
      %{tab_bar: %TabBar{} = tab_bar} ->
        case TabBar.get(tab_bar, id) do
          %Tab{} = tab -> {:ok, {:tab, tab}}
          nil -> {:error, :not_found}
        end

      _ ->
        {:error, :not_found}
    end
  end

  def resolve(state, {:window, id, generation}) do
    case Map.get(state.workspace.windows.map, id) do
      nil ->
        {:error, :not_found}

      %Window{accessibility_generation: current} when current != generation ->
        {:error, :stale_generation}

      %Window{content: {:buffer, buffer}}
      when id == state.workspace.windows.active and
             buffer != state.workspace.buffers.active ->
        {:error, :target_mismatch}

      %Window{} = window ->
        {:ok, {:window, window}}
    end
  end

  def resolve(state, %__MODULE__{surface: :completion, generation: generation, item_id: id}) do
    with %Completion{} = completion <- ModalWorkflow.completion(state),
         :ok <- generation(ModalWorkflow.completion_generation(state), generation) do
      case Completion.select_wire_id(completion, id) do
        {:ok, selected} -> {:ok, {:completion, selected}}
        :stale -> {:error, :not_found}
      end
    else
      nil -> missing_modal(state)
      {:error, _} = error -> error
    end
  end

  def resolve(state, %__MODULE__{surface: :picker, generation: generation} = target) do
    case state.shell_runtime.state do
      %{modal: {:picker, %{picker_ui: %{activation_offer: offer}}}} ->
        with :ok <- generation(offer.generation, generation) do
          resolve_picker_target(state, offer, target)
        end

      _ ->
        missing_modal(state)
    end
  end

  def resolve(state, %__MODULE__{surface: :file_tree, generation: generation, item_id: id}) do
    file_tree = state.workspace.file_tree

    case {file_tree.visibility, FileTreeState.resident_tree(file_tree)} do
      {visibility, %FileTree{} = tree} when visibility != :hidden ->
        with :ok <- generation(FileTreeState.presentation_generation(file_tree), generation) do
          resolve_tree_entry(tree, id)
        end

      _unavailable ->
        {:error, :not_found}
    end
  end

  # The quit prompt takes input before any other modal, so its choices resolve first.
  def resolve(
        %{session: %{pending_quit: %QuitPrompt{} = prompt}},
        %__MODULE__{
          surface: :command_completion,
          intent: :accept,
          generation: generation,
          item_id: id
        }
      ) do
    with {:ok, choice} <- QuitPrompt.resolve_activation(prompt, generation, id) do
      {:ok, {:quit_prompt, choice}}
    end
  end

  def resolve(
        %{shell_runtime: %{state: %{modal: {:conflict, %Conflict{} = conflict}}}},
        %__MODULE__{
          surface: :command_completion,
          intent: :accept,
          generation: generation,
          item_id: id
        }
      ) do
    with {:ok, choice} <- Conflict.resolve_activation(conflict, generation, id) do
      {:ok, {:conflict_prompt, choice}}
    end
  end

  # The existing minibuffer selection surface also carries generic text-prompt
  # choices. Resolve the modal owner first, independently of the editing mode;
  # ordinary command completion retains its stricter input/candidate fence.
  def resolve(
        %{shell_runtime: %{state: %{modal: {:prompt, %{prompt_ui: prompt}}}}},
        %__MODULE__{
          surface: :command_completion,
          intent: :accept,
          generation: generation,
          item_id: id
        }
      ) do
    with {:ok, _action} <- PromptState.resolve_activation(prompt, generation, id) do
      {:ok, {:prompt, generation, id}}
    end
  end

  def resolve(state, %__MODULE__{
        surface: :command_completion,
        generation: requested_generation,
        item_id: id
      }) do
    case {state.workspace.editing.mode, ModalWorkflow.command_completion(state)} do
      {:command, %{generation: current, candidates: candidates, filter_text: input}} ->
        with :ok <- generation(current, requested_generation),
             true <- input == state.workspace.editing.mode_state.input do
          resolve_command_candidate(candidates, id)
        else
          false -> {:error, :stale_generation}
          {:error, _} = error -> error
        end

      {:command, nil} ->
        {:error, :not_found}

      _ ->
        {:error, :target_mismatch}
    end
  end

  def resolve(state, %__MODULE__{
        surface: :timeline,
        intent: :review_file,
        generation: requested_generation,
        item_id: path
      })
      when is_binary(path) do
    timeline = state.workspace.agent_ui.edit_timeline

    with :ok <- generation(timeline.generation, requested_generation) do
      if EditTimeline.changed_file?(timeline, path),
        do: {:ok, {:timeline_file, requested_generation, path}},
        else: {:error, :not_found}
    end
  end

  def resolve(state, %__MODULE__{surface: :timeline, generation: generation, item_id: id}),
    do: resolve(state, {:timeline_entry, generation, id})

  def resolve(state, {:timeline_entry, generation, id}) when is_binary(id) do
    timeline = state.workspace.agent_ui.edit_timeline

    with :ok <- generation(timeline.generation, generation) do
      found = Enum.find_value(timeline.entries, &find_timeline_entry(&1, id))

      if found, do: {:ok, found}, else: {:error, :not_found}
    end
  end

  def resolve(_state, _target), do: {:error, :target_mismatch}

  @spec generation(non_neg_integer(), non_neg_integer()) :: :ok | {:error, reason()}
  defp generation(current, requested) when current == requested and requested != 0, do: :ok
  defp generation(_current, _requested), do: {:error, :stale_generation}

  @spec resolve_picker_target(EditorState.t(), ActivationOffer.t(), t()) ::
          {:ok, resolved()} | {:error, reason()}
  defp resolve_picker_target(_state, _offer, %__MODULE__{intent: :dismiss, item_id: ""}),
    do: {:ok, :picker_dismissal}

  defp resolve_picker_target(state, offer, %__MODULE__{
         intent: intent,
         generation: generation,
         item_id: <<id::32>>
       })
       when intent in [:activate_item, :resolve],
       do: resolve_picker_item(state, offer, generation, id)

  defp resolve_picker_target(_state, _offer, _target), do: {:error, :target_mismatch}

  @spec resolve_picker_item(
          EditorState.t(),
          ActivationOffer.t(),
          non_neg_integer(),
          non_neg_integer()
        ) ::
          {:ok, resolved()} | {:error, reason()}
  defp resolve_picker_item(state, offer, generation, id) do
    case ActivationOffer.resolve_item(offer, generation, id) do
      {:ok, index, item} -> resolve_picker_reference(state, {:picker_item, index, item})
      :error -> {:error, :not_found}
    end
  end

  @spec resolve_picker_reference(EditorState.t(), {:picker_item, non_neg_integer(), Item.t()}) ::
          {:ok, resolved()} | {:error, reason()}
  # A buffer row names a buffer that is still open: in the active tab, or in a tab behind the project home.
  defp resolve_picker_reference(
         state,
         {:picker_item, _index, %Item{id: {:buffer, pid}}} = resolved
       ) do
    if Enum.member?(MingaEditor.Handlers.BufferRegistry.buffer_inventory(state), pid),
      do: {:ok, resolved},
      else: {:error, :not_found}
  end

  defp resolve_picker_reference(_state, resolved), do: {:ok, resolved}

  @spec resolve_command_candidate([MingaEditor.MinibufferData.candidate()], binary()) ::
          {:ok, resolved()} | {:error, reason()}
  defp resolve_command_candidate(candidates, id) do
    case Enum.find(candidates, &(&1.label == id)) do
      nil -> {:error, :not_found}
      candidate -> {:ok, {:command_completion, candidate.label}}
    end
  end

  @spec find_timeline_entry({String.t(), [EditTimeline.Entry.t()]}, binary()) ::
          resolved() | nil
  defp find_timeline_entry({path, entries}, id) do
    case Enum.find(entries, &(EditTimeline.entry_id(path, &1) == id)) do
      nil -> nil
      entry -> {:timeline_entry, path, entry}
    end
  end

  @spec resolve_tree_entry(FileTree.t(), binary()) :: {:ok, resolved()} | {:error, reason()}
  defp resolve_tree_entry(tree, ""), do: {:ok, {:file_tree, tree, nil}}

  defp resolve_tree_entry(%FileTree{entries: entries} = tree, id) when is_list(entries) do
    case Enum.find(entries, &(Row.id_for(&1) == id)) do
      nil -> {:error, :not_found}
      entry -> {:ok, {:file_tree, tree, entry}}
    end
  end

  @spec missing_modal(EditorState.t()) :: {:error, reason()}
  defp missing_modal(state) do
    case state.shell_runtime.state do
      %{modal: :none} -> {:error, :not_found}
      %{modal: nil} -> {:error, :not_found}
      _ -> {:error, :target_mismatch}
    end
  end
end
