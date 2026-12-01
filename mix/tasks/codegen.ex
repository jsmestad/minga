defmodule Mix.Tasks.Codegen do
  @moduledoc "Refreshes protocol, language-alias and design token sources and checks generated output inventories."
  @shortdoc "Refreshes generated sources from their schemas"

  use Mix.Task

  alias Minga.Mix.DesignTokenGenerator
  alias Minga.Mix.LanguageAliasGenerator
  alias Minga.Mix.ProtocolGenerator

  @checked_output_dirs ~w(generated/elixir zig/src/generated)

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run([]) do
    ProtocolGenerator.run([])
    LanguageAliasGenerator.run([])
    DesignTokenGenerator.run([])
    check_output_inventories!()
  end

  def run(_args), do: Mix.raise("Usage: mix codegen")

  defp check_output_inventories! do
    expected =
      (ProtocolGenerator.generated_paths() ++
         LanguageAliasGenerator.generated_paths() ++ DesignTokenGenerator.generated_paths())
      |> Enum.group_by(&Path.dirname/1, &Path.basename/1)

    Enum.each(@checked_output_dirs, fn dir ->
      case Enum.sort(File.ls!(dir) -- Map.fetch!(expected, dir)) do
        [] -> :ok
        obsolete -> Mix.raise("Remove obsolete files from #{dir}: #{Enum.join(obsolete, ", ")}")
      end
    end)
  end
end
