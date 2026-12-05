defmodule MingaEditor.State.ModalOverlay.Conflict do
  @moduledoc """
  Modal-overlay payload for the conflict prompt.

  The conflict prompt asks the user to resolve a buffer/disk conflict. It is
  bound to a specific buffer process; `owner` carries that buffer pid so the
  modal can be auto-dismissed when its buffer dies or the user switches
  away.

  The path names the file in the question presented while this modal owns
  input.
  """

  @type owner :: pid()
  @type choice :: :reload | :keep

  @choices [{:reload, "Reload", "r"}, {:keep, "Keep edits", "k"}]
  @question_prefix "Changed on disk: "
  @file_label_bytes 255 - byte_size(@question_prefix)

  @type t :: %__MODULE__{
          buffer: pid(),
          path: String.t(),
          owner: owner(),
          opened_at: integer(),
          generation: pos_integer()
        }

  @enforce_keys [:buffer, :path, :owner, :generation]
  defstruct [:buffer, :path, :owner, :generation, opened_at: 0]

  @doc """
  Builds a conflict payload for an open buffer and its changed file.

  The owner is set to the buffer pid; callers can override via opts.
  """
  @spec new(pid(), String.t(), keyword()) :: t()
  def new(buffer, path, opts \\ []) when is_pid(buffer) and is_binary(path) do
    %__MODULE__{
      buffer: buffer,
      path: path,
      owner: Keyword.get(opts, :owner, buffer),
      opened_at: Keyword.get(opts, :opened_at, 0),
      generation: Integer.mod(System.unique_integer([:positive, :monotonic]), 0xFFFFFFFE) + 1
    }
  end

  @doc "The question displayed until the user reloads or keeps the buffer."
  @spec question(t()) :: String.t()
  def question(%__MODULE__{path: path}) do
    name = path |> Path.basename() |> String.replace_invalid()

    label =
      if byte_size(name) <= @file_label_bytes,
        do: name,
        else: String.byte_slice(name, 0, @file_label_bytes - byte_size("…")) <> "…"

    @question_prefix <> label
  end

  @doc "The offered answers in the order they appear: `{choice, label, key}`."
  @spec choices() :: [{choice(), String.t(), String.t()}]
  def choices, do: @choices

  @doc "Resolves a click only for the conflict question that offered it."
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
end
