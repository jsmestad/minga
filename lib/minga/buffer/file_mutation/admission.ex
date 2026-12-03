defmodule Minga.Buffer.FileMutation.Admission do
  @moduledoc "The admission token a file mutation may carry while it waits to write."

  @enforce_keys [:gate, :session, :call, :ref, :owner, :effect]
  defstruct [:gate, :session, :call, :ref, :owner, :effect]

  @type effect :: {:file, String.t()} | :lsp_command
  @type outcome :: :written | :dispatched | {:error, term()}
  @type t :: %__MODULE__{
          gate: :atomics.atomics_ref(),
          session: pid(),
          call: String.t(),
          ref: reference(),
          owner: pid(),
          effect: effect()
        }
end
