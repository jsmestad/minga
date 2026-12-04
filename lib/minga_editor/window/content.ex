defmodule MingaEditor.Window.Content do
  @moduledoc """
  Polymorphic content reference for window panes.

  A window can host any content type: a file buffer, an agent chat session,
  a terminal, etc. This module defines the authoritative tagged union for
  window content identity.

  ## Why a tagged tuple instead of a protocol?

  The reference identifies the owner independently of the pane. In a
  conversation pane it is the durable SessionManager ID, not a process or
  a copy of the transcript. Saved layouts retain that identity.

  ## Content types

  | Tag | Reference | Editable? |
  |-----|-----------|-----------|
  | `:buffer` | `pid()` (Buffer.Process) | Yes |
  | `:agent_chat` | Session ID | No |
  | `:subagent_peek` | Parent window and exact child invocation | No |
  | `:empty` | `:semantic` | No |

  `:empty` is the zero-buffers launchpad surface (#2689): the window stays
  open with no backing buffer, and the frontends render the semantic
  launchpad frame natively.
  """

  @type peek_ref :: {MingaEditor.Window.id(), MingaAgent.SessionManager.foreground_identity()}

  @typedoc """
  A content reference identifying what a window pane displays.
  """
  @type t ::
          {:buffer, pid()}
          | {:agent_chat, String.t()}
          | {:subagent_peek, peek_ref()}
          | {:empty, :semantic}

  @doc "Creates a buffer content reference."
  @spec buffer(pid()) :: t()
  def buffer(pid) when is_pid(pid), do: {:buffer, pid}

  @spec agent_chat(String.t()) :: t()
  def agent_chat(id) when is_binary(id), do: {:agent_chat, id}

  @doc "References one child in a peek beside its originating conversation window."
  @spec subagent_peek(peek_ref()) :: t()
  def subagent_peek({parent_window, {parent_task, {_request, _checkpoint, _call}}} = ref)
      when is_integer(parent_window) and is_binary(parent_task),
      do: {:subagent_peek, ref}

  @doc "Creates a semantic empty-state (launchpad) content reference."
  @spec empty() :: t()
  def empty, do: {:empty, :semantic}

  @doc "Returns the buffer pid if this is a buffer content reference, nil otherwise."
  @spec buffer_pid(t()) :: pid() | nil
  def buffer_pid({:buffer, pid}), do: pid
  def buffer_pid(_other), do: nil

  @doc """
  Returns the underlying pid for any content type.

  For `:buffer`, this is the Buffer.Process pid. Semantic panes (agent
  chat, empty state) have no underlying buffer pid.
  """
  @spec pid(t()) :: pid() | nil
  def pid({:buffer, p}), do: p
  def pid(_other), do: nil

  @doc "Returns true if this content reference is a file buffer."
  @spec buffer?(t()) :: boolean()
  def buffer?({:buffer, _pid}), do: true
  def buffer?(_other), do: false

  @doc "Returns true if this content reference is an agent chat."
  @spec agent_chat?(t()) :: boolean()
  def agent_chat?({:agent_chat, _id}), do: true
  def agent_chat?(_other), do: false

  @doc "Returns true if this content reference is the empty-state launchpad."
  @spec empty?(t()) :: boolean()
  def empty?({:empty, :semantic}), do: true
  def empty?(_other), do: false

  @doc "Returns true if the content is editable (supports insert mode)."
  @spec editable?(t()) :: boolean()
  def editable?({:buffer, _pid}), do: true
  def editable?(_other), do: false
end
