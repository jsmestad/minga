defmodule MingaEditor.State.RegisterAppendLaws do
  # Lynx invokes Lake in an external process.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias MingaEditor.State.Registers

  @moduletag timeout: 120_000

  laws "a named append mirrors the complete named register in the unnamed register" do
    # Equal-type appends do not normalize line endings. Mixed-type cases are
    # covered by actual yank/delete and put key sequences in PasteRegisterTest.
    cutoff(&:binary.replace/4)

    law(
      same_type_append(previous, fragment),
      requires: is_binary(previous) and is_binary(fragment),
      expects:
        {append_projection(previous, fragment, :charwise),
         append_projection(previous, fragment, :linewise)} === {true, true},
      proof: ~LEAN"""
      cases previous <;> simp [«same_type_append:requires/2», Erlang.erlang.«is_binary/1»,
        Lynx.Term.true, Lynx.Term.false] at requires
      case bitstring bytes bits valid =>
        cases bits with
        | mk value bound =>
          cases value <;> simp [Erlang.erlang.«is_binary/1», Lynx.Term.true,
            Lynx.Term.false] at requires
          case zero =>
            cases fragment <;> try simp [Erlang.erlang.«is_binary/1», Lynx.Term.true,
              Lynx.Term.false] at requires
            case bitstring fbytes fbits fvalid =>
              cases fbits with
              | mk fvalue fbound =>
                cases fvalue <;> simp [Erlang.erlang.«is_binary/1», Lynx.Term.true,
                  Lynx.Term.false] at requires
                case zero =>
                  simp +decide [«same_type_append:ensures/2», «append_projection/3»,
                    Elixir.MingaEditor.State.Registers.«append_named/3»,
                    Elixir.MingaEditor.State.Registers.«append_entry/2»,
                    Elixir.MingaEditor.State.Registers.«linewise_text/1»,
                    Elixir.MingaEditor.State.Registers.«get/2»,
                    Elixir.Map.«get/2», Elixir.Map.«get/3»,
                    Bind.bind, Except.bind, Lynx.Except.guard, Lynx.Except.tryWith,
                    Erlang.erlang.«is_map/1»,
                    Lynx.Term.getMapKeys, Erlang.maps.«put/3», Erlang.maps.«update/3»,
                    Lynx.Term.mapPut, Lynx.Term.Bitstring.binarySegment_aligned,
                    Lynx.Term.Bitstring.append, Erlang.erlang.«=:=/2»]
      """
    )
  end

  defp append_projection(previous, fragment, type) do
    reg = %Registers{registers: %{"a" => {previous, type}}}
    {updated, entry} = Registers.append_named(reg, "a", {fragment, type})
    Registers.get(updated, "a") === entry and Registers.get(updated, "") === entry
  end
end
