defmodule MingaAgent.Session.LiveEffects do
  @moduledoc "The admitted effects and compact owner receipts of one live tool invocation."

  alias Minga.Buffer.EffectAdmission
  alias Minga.Buffer.FileMutation.Admission

  @type t :: %__MODULE__{
          paths: [String.t()],
          written: [String.t()],
          active: Admission.t() | nil,
          dispatched?: boolean(),
          unknown: [Admission.effect()]
        }
  defstruct paths: [], written: [], active: nil, dispatched?: false, unknown: []

  @spec plan(t(), [String.t()]) :: t()
  def plan(%__MODULE__{} = effects, paths), do: %{effects | paths: paths}

  @spec open(t(), Admission.t()) :: t()
  def open(%__MODULE__{active: nil} = effects, %Admission{} = admission) do
    paths =
      case {effects.paths, admission.effect} do
        {[], {:file, path}} -> [path]
        {paths, _effect} -> paths
      end

    %{effects | active: admission, paths: paths}
  end

  @spec settled(t(), reference(), Admission.outcome() | :unknown) :: t()
  def settled(
        %__MODULE__{active: %Admission{ref: ref, effect: {:file, path}}} = effects,
        ref,
        :written
      ),
      do: %{effects | active: nil, written: [path | effects.written]}

  def settled(%__MODULE__{active: %Admission{ref: ref}} = effects, ref, :dispatched),
    do: %{effects | active: nil, dispatched?: true}

  def settled(%__MODULE__{active: %Admission{ref: ref, effect: effect}} = effects, ref, :unknown),
    do: %{effects | active: nil, unknown: [effect | effects.unknown]}

  def settled(%__MODULE__{active: %Admission{ref: ref}} = effects, ref, _result),
    do: %{effects | active: nil}

  def settled(%__MODULE__{} = effects, _ref, _result), do: effects

  @doc "Closes admission before waiting on an already claimed effect."
  @spec seal(t()) :: t()
  def seal(%__MODULE__{active: nil} = effects), do: effects

  def seal(%__MODULE__{active: %Admission{} = admission} = effects) do
    case EffectAdmission.seal(admission) do
      :claimed -> effects
      :not_claimed -> %{effects | active: nil}
    end
  end

  @doc "Drains the owner's receipt, not an acknowledgement from the replaceable tool worker."
  @spec settle_claimed(t()) :: t()
  def settle_claimed(%__MODULE__{active: nil} = effects), do: effects

  def settle_claimed(
        %__MODULE__{active: %Admission{ref: ref, call: call, owner: owner}} = effects
      ) do
    monitor = Process.monitor(owner)

    receive do
      {:live_effect_settled, ^call, ^ref, outcome} ->
        Process.demonitor(monitor, [:flush])
        settled(effects, ref, outcome)

      {:DOWN, ^monitor, :process, ^owner, _reason} ->
        settled(effects, ref, :unknown)
    end
  end

  @spec status(t()) :: :not_executed | :partially_executed | :indeterminate
  def status(%__MODULE__{unknown: [_ | _]}), do: :indeterminate
  def status(%__MODULE__{written: [], dispatched?: false}), do: :not_executed
  def status(%__MODULE__{}), do: :partially_executed

  @spec file_report(t()) :: String.t()
  def file_report(%__MODULE__{
        paths: paths,
        written: written,
        dispatched?: dispatched?,
        unknown: unknown
      }) do
    written = Enum.reverse(written)
    unknown_files = for {:file, path} <- unknown, do: path

    report =
      "Written: #{names(written)}\n  Not written: #{names((paths -- written) -- unknown_files)}"

    report = if dispatched?, do: report <> "\n  Language-server command dispatched.", else: report

    report =
      if unknown_files == [],
        do: report,
        else: report <> "\n  Unconfirmed files: #{names(unknown_files)}"

    if :lsp_command in unknown,
      do: report <> "\n  Language-server command dispatch is unconfirmed.",
      else: report
  end

  @spec names([String.t()]) :: String.t()
  defp names([]), do: "none"
  defp names(paths), do: Enum.join(paths, ", ")
end
