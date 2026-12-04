# From the repository root, with Elan on PATH:
# MIX_ENV=test mix deps.get && MIX_ENV=test mix compile && elixir scripts/lynx/check.exs
root = Path.expand("../..", __DIR__)
toolchain = root |> Path.join("lean-toolchain") |> File.read!() |> String.trim()

Mix.install(
  [{:lynx, github: "josevalim/lynx", ref: "97be49143f975f9c5b1373e5d5f8713972d9ab16"}],
  system_env: [{"ELAN_TOOLCHAIN", toolchain}]
)

for ebin <- Path.wildcard(Path.join(root, "_build/test/lib/*/ebin")), do: Code.append_path(ebin)

ExUnit.start()

case Path.wildcard(Path.join(root, "test/**/*_laws.exs")) do
  [] -> raise "no Lynx laws found under test/"
  files -> Enum.each(files, &Code.require_file/1)
end
