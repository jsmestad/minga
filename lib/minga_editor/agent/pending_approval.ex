defmodule MingaEditor.Agent.PendingApproval do
  @moduledoc """
  A displayed approval bound to the Session process that published it.

  The PID is an ephemeral attachment, not durable session identity. Frontend models receive only the public approval; they never receive this routing handle.
  """

  alias MingaAgent.ToolApproval.Public

  @enforce_keys [:session_pid, :approval, :offer]
  defstruct [:session_pid, :approval, :offer]

  @type t :: %__MODULE__{
          session_pid: pid(),
          approval: Public.t(),
          offer: pos_integer()
        }

  @doc "Binds a complete approval to its originating Session process."
  @spec new(pid(), Public.t()) :: t()
  def new(session_pid, %Public{} = approval) when is_pid(session_pid) do
    %__MODULE__{
      session_pid: session_pid,
      approval: approval,
      offer: System.unique_integer([:positive, :monotonic])
    }
  end

  @doc "Returns the public approval without its routing attachment."
  @spec public(t() | nil) :: Public.t() | nil
  def public(%__MODULE__{approval: approval}), do: approval
  def public(nil), do: nil

  @doc "The opaque presentation identity of this exact approval, or zero when absent."
  @spec offer(t() | nil) :: non_neg_integer()
  def offer(%__MODULE__{offer: offer}), do: offer
  def offer(nil), do: 0
end
