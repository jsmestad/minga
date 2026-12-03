defmodule Minga.Buffer.FileMutation.Admission do
  @moduledoc "A one-shot admission shared between the Session and the process that can commit an effect."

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

  @spec new(pid(), String.t(), pid(), effect()) :: t()
  def new(session, call, owner, effect),
    do: %__MODULE__{
      gate: :atomics.new(1, []),
      session: session,
      call: call,
      ref: make_ref(),
      owner: owner,
      effect: effect
    }

  @doc "Claims the effect in its owner, immediately before the write or command dispatch."
  @spec claim(t() | nil) :: :ok | {:error, :stopped}
  def claim(nil), do: :ok

  def claim(%__MODULE__{gate: gate, owner: owner}) when owner == self() do
    case :atomics.compare_exchange(gate, 1, 0, 1) do
      :ok -> :ok
      2 -> {:error, :stopped}
    end
  end

  @doc "Fences an unclaimed effect. Only an already claimed effect owes the Session a receipt."
  @spec seal(t()) :: :claimed | :not_claimed
  def seal(%__MODULE__{gate: gate}) do
    case :atomics.compare_exchange(gate, 1, 0, 2) do
      1 -> :claimed
      _ -> :not_claimed
    end
  end

  @doc "Whether the owner could have changed disk before it disappeared."
  @spec claimed?(t() | nil) :: boolean()
  def claimed?(nil), do: false
  def claimed?(%__MODULE__{gate: gate}), do: :atomics.get(gate, 1) == 1

  @doc "Delivers the owner's outcome independently of the tool worker."
  @spec settled(t() | nil, outcome()) :: :ok
  def settled(nil, _outcome), do: :ok

  def settled(%__MODULE__{owner: owner} = admission, outcome) when owner == self() do
    send(admission.session, {:live_effect_settled, admission.call, admission.ref, outcome})
    :ok
  end
end
