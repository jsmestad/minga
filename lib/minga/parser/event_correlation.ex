defmodule Minga.Parser.EventCorrelation do
  @moduledoc """
  Opaque correlation metadata for parser events delivered to editor presentation.

  The generation changes whenever a buffer PID is registered with different parser
  configuration. The version identifies the parse that produced the event. The sequence
  is the buffer change sequence that parse read, so a consumer that has since seen a
  newer change knows the event describes older text.
  """

  alias Minga.Buffer.ChangeLog

  @enforce_keys [:generation, :version]
  defstruct [:generation, :version, sequence: 0]

  @type generation :: reference()
  @type t :: %__MODULE__{
          generation: generation(),
          version: non_neg_integer(),
          sequence: ChangeLog.sequence()
        }

  @doc "Creates correlation metadata for a registration generation, parse version and the buffer sequence it read."
  @spec new(generation(), non_neg_integer(), ChangeLog.sequence()) :: t()
  def new(generation, version, sequence \\ 0)
      when is_reference(generation) and version >= 0 and is_integer(sequence) and sequence >= 0 do
    %__MODULE__{generation: generation, version: version, sequence: sequence}
  end
end
