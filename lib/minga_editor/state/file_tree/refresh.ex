defmodule MingaEditor.State.FileTree.Refresh do
  @moduledoc """
  Pure semantic ownership for file-tree refresh intent.

  The effect scheduler owns worker lifecycle, queueing, cancellation, and terminal
  delivery. This value owns only the current debounce token and the newest
  request whose result may still update the file tree.
  """

  @typedoc "A token carried by one debounce timer message."
  @type debounce_token :: reference()

  @typedoc "A scheduler request token correlated with the root it scanned."
  @type request_token :: reference()

  @type request :: %{token: request_token()}

  @typedoc "Refresh debounce, admission, and bounded-admission retry correlation."
  @type phase ::
          {:idle, non_neg_integer()}
          | {:debounced, debounce_token(), non_neg_integer()}
          | {:admitted, String.t(), request()}

  @type creation :: {:new_file | :new_folder, String.t()}

  @type t :: %__MODULE__{
          phase: phase(),
          selection_path: String.t() | nil,
          previous_root: String.t() | nil,
          creation: creation() | nil,
          trailing_token: debounce_token() | nil
        }

  defstruct phase: {:idle, 0},
            selection_path: nil,
            previous_root: nil,
            creation: nil,
            trailing_token: nil

  @doc "Starts a topology scan, retaining selection and creation intent omitted by the new request."
  @spec prepare_scan(t(), keyword()) :: t()
  def prepare_scan(%__MODULE__{} = refresh, opts) do
    %__MODULE__{
      previous_root: refresh.previous_root,
      selection_path: Keyword.get(opts, :selection_path, refresh.selection_path),
      creation: Keyword.get(opts, :creation, refresh.creation)
    }
  end

  @doc "Starts a root scan with fresh selection and creation intent, retaining the root to clean up."
  @spec prepare_root_scan(t(), String.t() | nil) :: t()
  def prepare_root_scan(%__MODULE__{} = refresh, departing_root) do
    %__MODULE__{previous_root: refresh.previous_root || departing_root}
  end

  @doc "Keeps an admitted topology scan authoritative and queues one subsequent refresh."
  @spec defer_debounce(t(), debounce_token()) :: t()
  def defer_debounce(%__MODULE__{phase: {:admitted, _, _}} = refresh, token)
      when is_reference(token),
      do: %{refresh | trailing_token: refresh.trailing_token || token}

  @doc "Records one debounce intent, leaving an existing timer authoritative and invalidating older result authority."
  @spec request_debounce(t(), debounce_token()) :: {:scheduled | :already_scheduled, t()}
  def request_debounce(
        %__MODULE__{phase: {:debounced, existing_token, _attempt}} = refresh,
        token
      )
      when is_reference(token) do
    {:already_scheduled, %{refresh | phase: {:debounced, existing_token, 0}}}
  end

  def request_debounce(%__MODULE__{} = refresh, token) when is_reference(token) do
    {:scheduled, %{refresh | phase: {:debounced, token, 0}}}
  end

  @doc "Re-arms one correlated debounce after scheduler admission pressure."
  @spec retry_debounce(t(), debounce_token()) :: {pos_integer(), t()}
  def retry_debounce(%__MODULE__{phase: {:idle, attempt}} = refresh, token)
      when is_reference(token) do
    next_attempt = attempt + 1
    {next_attempt, %{refresh | phase: {:debounced, token, next_attempt}}}
  end

  @doc "Consumes only the currently correlated debounce timer message."
  @spec debounce_elapsed(t(), debounce_token()) ::
          {:current, non_neg_integer(), t()} | {:stale, t()}
  def debounce_elapsed(%__MODULE__{phase: {:debounced, token, attempt}} = refresh, token)
      when is_reference(token) do
    {:current, attempt, %{refresh | phase: {:idle, attempt}}}
  end

  def debounce_elapsed(%__MODULE__{} = refresh, token) when is_reference(token) do
    {:stale, refresh}
  end

  @doc "Correlates the newest admitted scheduler request with its scanned root."
  @spec request_admitted(t(), String.t(), request_token()) :: t()
  def request_admitted(%__MODULE__{phase: {:idle, _attempt}} = refresh, root, token)
      when is_binary(root) and is_reference(token) do
    %{refresh | phase: {:admitted, Path.expand(root), %{token: token}}}
  end

  @doc "Classifies and consumes a terminal result for the semantic current request."
  @spec request_finished(t(), String.t(), request_token()) ::
          {:current | :stale, t()}
  def request_finished(
        %__MODULE__{phase: {:admitted, root, %{token: token}}} = refresh,
        root,
        token
      )
      when is_binary(root) and is_reference(token) do
    next =
      case refresh.trailing_token do
        nil -> invalidate(refresh)
        trailing_token -> %__MODULE__{phase: {:debounced, trailing_token, 0}}
      end

    {:current, next}
  end

  def request_finished(%__MODULE__{} = refresh, root, token)
      when is_binary(root) and is_reference(token) do
    {:stale, refresh}
  end

  @doc "Invalidates every timer and result correlation when the tree lifecycle changes."
  @spec invalidate(t()) :: t()
  def invalidate(%__MODULE__{}), do: %__MODULE__{}
end
