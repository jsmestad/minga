defmodule MingaEditor.State.Tab.File do
  @moduledoc "File-tab payload owned by `MingaEditor.State.Tab`."
  defstruct file_ref: nil, conversation_return: nil, conversation_buffer: nil

  @type t :: %__MODULE__{
          file_ref: Minga.Project.FileRef.t() | nil,
          conversation_return: MingaEditor.State.Tab.Agent.navigation_target() | nil,
          conversation_buffer: pid() | nil
        }
end
