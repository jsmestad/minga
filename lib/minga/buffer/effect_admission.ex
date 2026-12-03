defmodule Minga.Buffer.EffectAdmission do
  @moduledoc "Owns the one-shot gate and delivers the effect owner's outcome to the Session."

  alias Minga.Buffer.FileMutation.Admission

  @spec new(pid(), String.t(), pid(), Admission.effect()) :: Admission.t()
  def new(session, call, owner, effect),
    do: %Admission{
      gate: :atomics.new(1, []),
      session: session,
      call: call,
      ref: make_ref(),
      owner: owner,
      effect: effect
    }

  @doc "Claims the effect in its owner, immediately before the write or command dispatch."
  @spec claim(Admission.t() | nil) :: :ok | {:error, :stopped}
  def claim(nil), do: :ok

  def claim(%Admission{gate: gate, owner: owner}) when owner == self() do
    case :atomics.compare_exchange(gate, 1, 0, 1) do
      :ok -> :ok
      2 -> {:error, :stopped}
    end
  end

  @doc "Fences an unclaimed effect. Only an already claimed effect owes the Session a receipt."
  @spec seal(Admission.t()) :: :claimed | :not_claimed
  def seal(%Admission{gate: gate}) do
    case :atomics.compare_exchange(gate, 1, 0, 2) do
      1 -> :claimed
      _ -> :not_claimed
    end
  end

  @doc "Whether the owner could have changed disk before it disappeared."
  @spec claimed?(Admission.t() | nil) :: boolean()
  def claimed?(nil), do: false
  def claimed?(%Admission{gate: gate}), do: :atomics.get(gate, 1) == 1

  @doc "Delivers the owner's outcome independently of the tool worker."
  @spec settled(Admission.t() | nil, Admission.outcome()) :: :ok
  def settled(nil, _outcome), do: :ok

  def settled(%Admission{owner: owner} = admission, outcome) when owner == self() do
    send(admission.session, {:live_effect_settled, admission.call, admission.ref, outcome})
    :ok
  end
end
